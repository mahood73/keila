defmodule Keila.Mailings.WelcomeSequenceTest do
  use Keila.DataCase, async: false
  use Oban.Testing, repo: Keila.Repo
  import Phoenix.ConnTest
  @endpoint KeilaWeb.Endpoint
  alias Keila.Contacts
  alias Keila.Contacts.Contact

  alias Keila.Mailings.{
    DeliveryWorker,
    Message,
    WelcomeRun,
    WelcomeStep,
    WelcomeSequence,
    WelcomeSequenceWorker
  }

  setup do
    group = insert!(:group)
    project = insert!(:project, group_id: group.id)
    sender = insert!(:mailings_sender, project_id: project.id, config: %{type: "test"})
    {:ok, form} = Contacts.create_empty_form(project.id)

    {:ok, form} =
      Contacts.update_form(form.id, %{
        sender_id: sender.id,
        settings: %{
          id: form.settings.id,
          captcha_required: false,
          double_opt_in_required: true,
          welcome_enabled: true
        },
        welcome_email: %{
          type: :markdown,
          subject: "Welcome 1",
          text_body: "Hello {{ contact.first_name }}. [Unsubscribe]({{ unsubscribe_link }})"
        }
      })

    {:ok, form} = WelcomeSequence.configure(form.id, [followup("Welcome 2", 86400)])
    %{project: project, sender: sender, form: form}
  end

  defp followup(subject, delay) do
    %{
      delay_seconds: delay,
      email: %{
        type: :markdown,
        subject: subject,
        text_body: "Later {{ contact.first_name }}. [Unsubscribe]({{ unsubscribe_link }})"
      }
    }
  end

  defp signup(form, email \\ "reader@example.invalid") do
    {:ok, pending} =
      Contacts.create_form_params(form.id, %{"email" => email, "first_name" => "Reader"})

    params = %{
      "form_params_id" => pending.id,
      "double_opt_in_hmac" => Contacts.double_opt_in_hmac(form.id, pending.id)
    }

    {:ok, contact} = Contacts.perform_form_action(form, params)
    run = Repo.get_by!(WelcomeRun, form_id: form.id, source_key: pending.id)
    step = Repo.get_by!(WelcomeStep, run_id: run.id, position: 0)
    {contact, run, step, params}
  end

  defp queue(step) do
    message = Repo.get_by!(Message, welcome_step_id: step.id)
    if message.status == :ready, do: Repo.update!(change(message, status: :queued)), else: message
  end

  defp deliver(step) do
    message = queue(step)
    DeliveryWorker.perform(%Oban.Job{args: %{"message_id" => message.id}})
  end

  defp make_due(step) do
    Repo.update!(change(step, due_at: DateTime.utc_now(:second)))
    assert :ok = perform_job(WelcomeSequenceWorker, %{step_id: step.id})
    Repo.reload!(step)
  end

  test "no welcome before confirmation, no backfill, and confirmation replay is inert", %{
    form: form,
    project: project
  } do
    imported = insert!(:contact, project_id: project.id)
    assert [] = Repo.all(WelcomeRun)

    assert {:ok, %Contacts.FormParams{} = pending} =
             Contacts.perform_form_action(form, %{"email" => "new@example.invalid"})

    assert [] = Repo.all(WelcomeRun)
    assert [] = Repo.all(from(m in Message, where: not is_nil(m.welcome_step_id)))

    params = %{
      "form_params_id" => pending.id,
      "double_opt_in_hmac" => Contacts.double_opt_in_hmac(form.id, pending.id)
    }

    assert {:ok, contact} = Contacts.perform_form_action(form, params)
    assert length(Repo.all(WelcomeRun)) == 1
    Contacts.delete_form_params(pending.id)
    assert {:ok, same} = Contacts.perform_form_action(form, params)
    assert same.id == contact.id
    assert length(Repo.all(WelcomeRun)) == 1
    assert Repo.aggregate(from(m in Message, where: not is_nil(m.welcome_step_id)), :count) == 1
    assert Repo.reload!(imported).status == :active
    assert Repo.aggregate(Keila.Mailings.Campaign, :count) == 0
  end

  test "HTML template welcome and follow-up messages retain their unsubscribe URLs in text", %{
    form: form,
    project: project
  } do
    template =
      insert!(:template,
        project_id: project.id,
        type: :html,
        html_body: """
        <html><body>
          <p>Welcome to the newsletter.<br>Enjoy your book.</p>
          <p><a href="https://example.com/book.pdf">Download your book</a></p>
          <p><a href="{{ unsubscribe_link }}">Unsubscribe</a></p>
        </body></html>
        """
      )

    {:ok, form} =
      Contacts.update_form(form.id, %{
        welcome_email: %{type: :html, subject: "Welcome 1", template_id: template.id}
      })

    {:ok, form} =
      WelcomeSequence.configure(form.id, [
        %{
          delay_seconds: 86400,
          email: %{type: :html, subject: "Welcome 2", template_id: template.id}
        }
      ])

    {_contact, run, first, _params} = signup(form)
    assert :ok = deliver(first)
    first_message = Repo.get_by!(Message, welcome_step_id: first.id)
    second = Repo.get_by!(WelcomeStep, run_id: run.id, position: 1) |> make_due()
    assert :ok = deliver(second)
    second_message = Repo.get_by!(Message, welcome_step_id: second.id)

    for message <- [first_message, second_message] do
      link = Keila.Mailings.get_unsubscribe_link(project.id, message.id)
      assert message.html_body =~ link

      assert message.text_body =~
               "Welcome to the newsletter.\nEnjoy your book.\n\nDownload your book"

      assert message.text_body =~ "Unsubscribe (#{link})"
      assert message.text_body =~ "Download your book (https://example.com/book.pdf)"
    end
  end

  test "invalid and expired confirmations cannot enrol or reactivate a contact", %{form: form} do
    {:ok, pending} = Contacts.create_form_params(form.id, %{"email" => "expired@example.invalid"})
    Repo.update!(change(pending, expires_at: DateTime.add(DateTime.utc_now(:second), -1)))

    params = %{
      "form_params_id" => pending.id,
      "double_opt_in_hmac" => Contacts.double_opt_in_hmac(form.id, pending.id)
    }

    assert {:error, _} = Contacts.perform_form_action(form, params)

    assert {:error, _} =
             Contacts.perform_form_action(form, Map.put(params, "double_opt_in_hmac", "wrong"))

    assert [] = Repo.all(WelcomeRun)
    assert [] = Repo.all(Contact)
  end

  test "next delay starts only at verified handoff and last step ends the run", %{form: form} do
    {_, run, first, _} = signup(form)
    assert length(Repo.all(WelcomeStep)) == 1
    assert :ok = deliver(first)
    assert_receive {:email, %{subject: "Welcome 1"}}
    sent = Repo.reload!(first)
    message = Repo.get_by!(Message, welcome_step_id: first.id)
    next = Repo.get_by!(WelcomeStep, run_id: run.id, position: 1)
    assert next.due_at == DateTime.add(message.sent_at, 86400)
    assert sent.accepted_at == message.sent_at

    assert %{scheduled_at: scheduled} =
             Repo.get_by!(Oban.Job,
               worker: "Keila.Mailings.WelcomeSequenceWorker",
               args: %{"step_id" => next.id}
             )

    assert DateTime.compare(scheduled, next.due_at) == :eq
    assert {:snooze, seconds} = perform_job(WelcomeSequenceWorker, %{step_id: next.id})
    assert seconds > 86300
    assert is_nil(Repo.get_by(Message, welcome_step_id: next.id))
    next = make_due(next)
    assert :ok = deliver(next)
    assert_receive {:email, %{subject: "Welcome 2"}}
    assert Repo.reload!(run).status == :completed
    assert length(Repo.all(WelcomeStep)) == 2
    assert {:cancel, _} = deliver(next)
    refute_receive {:email, _}
    assert Repo.aggregate(Keila.Mailings.Campaign, :count) == 0
  end

  test "two follow-ups use their own delays and stop after Welcome 3", %{form: form} do
    {:ok, form} =
      WelcomeSequence.configure(form.id, [
        followup("Welcome 2", 172_800),
        followup("Welcome 3", 432_000)
      ])

    {_, run, first, _} = signup(form)
    assert :ok = deliver(first)
    assert_receive {:email, %{subject: "Welcome 1"}}
    second = Repo.get_by!(WelcomeStep, run_id: run.id, position: 1)
    assert second.due_at == DateTime.add(Repo.reload!(first).accepted_at, 172_800)
    assert is_nil(Repo.get_by(WelcomeStep, run_id: run.id, position: 2))
    second = make_due(second)
    assert :ok = deliver(second)
    assert_receive {:email, %{subject: "Welcome 2"}}
    third = Repo.get_by!(WelcomeStep, run_id: run.id, position: 2)
    assert third.due_at == DateTime.add(Repo.reload!(second).accepted_at, 432_000)
    assert :ok = deliver(make_due(third))
    assert_receive {:email, %{subject: "Welcome 3"}}
    assert Repo.reload!(run).status == :completed
    assert Repo.aggregate(WelcomeStep, :count) == 3
    assert Repo.aggregate(Message, :count) == 3
    assert {:cancel, _} = deliver(third)
    refute_receive {:email, _}
    assert Repo.aggregate(Keila.Mailings.Campaign, :count) == 0
  end

  test "native scheduler and delivery worker handle the first message", %{form: form} do
    {_, _, step, _} = signup(form)
    assert :ok = schedule_messages()
    message = Repo.get_by!(Message, welcome_step_id: step.id)
    assert message.status == :queued

    job =
      Repo.get_by!(Oban.Job,
        worker: "Keila.Mailings.DeliveryWorker",
        args: %{"message_id" => message.id}
      )

    assert :ok = DeliveryWorker.perform(job)
    assert_receive {:email, %{subject: "Welcome 1"}}
  end

  test "preparation replay and overlapping delivery jobs never add another Message or send", %{
    form: form
  } do
    {_, run, first, _} = signup(form)
    assert :ok = deliver(first)
    assert_receive {:email, _}
    step = Repo.get_by!(WelcomeStep, run_id: run.id, position: 1) |> make_due()
    assert :ok = perform_job(WelcomeSequenceWorker, %{step_id: step.id})
    assert Repo.aggregate(from(m in Message, where: m.welcome_step_id == ^step.id), :count) == 1
    message = queue(step)
    job = %Oban.Job{args: %{"message_id" => message.id}}
    assert :ok = DeliveryWorker.perform(job)
    assert_receive {:email, _}
    assert {:cancel, _} = DeliveryWorker.perform(job)
    refute_receive {:email, _}
  end

  test "a new confirmed signup cancels the same form, but replay does not restart", %{form: form} do
    {contact, run, first, params} = signup(form)
    assert :ok = deliver(first)
    assert_receive {:email, _}
    pending = Repo.get_by!(WelcomeStep, run_id: run.id, position: 1)
    {same, newer, _, _} = signup(form)
    assert same.id == contact.id
    assert newer.id != run.id
    assert Repo.reload!(run).status == :cancelled
    assert Repo.reload!(pending).status == :cancelled
    assert {:ok, _} = Contacts.perform_form_action(form, params)
    assert Repo.reload!(newer).status == :active
    assert Repo.aggregate(WelcomeRun, :count) == 2
  end

  test "unsubscribe cancels queued follow-up and old confirmation cannot reactivate", %{
    form: form
  } do
    {contact, run, first, params} = signup(form)
    assert :ok = deliver(first)
    assert_receive {:email, _}
    next = Repo.get_by!(WelcomeStep, run_id: run.id, position: 1) |> make_due()
    message = queue(next)
    first_message = Repo.get_by!(Message, welcome_step_id: first.id)
    assert :ok = Keila.Mailings.unsubscribe_from_message(first_message.id)
    assert Repo.reload!(contact).status == :unsubscribed
    assert Repo.reload!(next).status == :cancelled
    assert {:cancel, _} = DeliveryWorker.perform(%Oban.Job{args: %{"message_id" => message.id}})
    refute_receive {:email, _}
    assert {:ok, still_unsubscribed} = Contacts.perform_form_action(form, params)
    assert still_unsubscribed.status == :unsubscribed
  end

  test "an already-used old unsubscribe link stops a resubscription", %{form: form} do
    {contact, _, first, _} = signup(form)
    assert :ok = deliver(first)
    assert_receive {:email, _}
    message = Repo.get_by!(Message, welcome_step_id: first.id)
    Keila.Mailings.unsubscribe_from_message(message.id)
    {_, new_run, new_first, _} = signup(form)
    assert Repo.reload!(contact).status == :active
    Keila.Mailings.unsubscribe_from_message(message.id)
    assert Repo.reload!(contact).status == :unsubscribed
    assert Repo.reload!(new_run).status == :cancelled
    assert Repo.reload!(new_first).status == :cancelled
    assert {:cancel, _} = deliver(new_first)
    refute_receive {:email, _}
  end

  test "current suppression is checked even when the message was already queued", %{form: form} do
    {contact, run, first, _} = signup(form)
    message = queue(first)
    # Simulate a status change bypassing the normal cancellation callback.
    Repo.update!(change(contact, status: :unreachable))
    assert {:cancel, _} = DeliveryWorker.perform(%Oban.Job{args: %{"message_id" => message.id}})
    assert Repo.reload!(run).status == :cancelled
    refute_receive {:email, _}
  end

  test "disabling, re-enabling and structural edits never release old work", %{form: form} do
    {_, run, first, _} = signup(form)
    {:ok, disabled} = Contacts.update_form(form.id, %{welcome_followups_enabled: false})
    assert Repo.reload!(run).status == :cancelled
    {:ok, enabled} = Contacts.update_form(disabled.id, %{welcome_followups_enabled: true})
    assert {:cancel, _} = deliver(first)
    {_, newer, _, _} = signup(enabled)
    {:ok, _} = Contacts.update_form(enabled.id, %{welcome_followups: []})
    assert Repo.reload!(newer).status == :cancelled
    refute_receive {:email, _}
  end

  test "content edits apply after queueing; a delay edit does not move the appointment", %{
    form: form
  } do
    {_, run, first, _} = signup(form)
    assert :ok = deliver(first)
    assert_receive {:email, _}
    next = Repo.get_by!(WelcomeStep, run_id: run.id, position: 1)
    due_at = next.due_at
    original = hd(form.welcome_followups)

    {:ok, edited} =
      Contacts.update_form(form.id, %{
        welcome_followups: [
          %{
            id: original.id,
            delay_seconds: 123,
            email: %{
              id: original.email.id,
              type: :markdown,
              subject: "Edited before handoff",
              text_body: "Fresh content"
            }
          }
        ]
      })

    assert edited.welcome_sequence_revision == form.welcome_sequence_revision
    assert Repo.reload!(next).due_at == due_at
    next = make_due(next)
    queue(next)
    assert :ok = deliver(next)
    assert_receive {:email, %{subject: "Edited before handoff", text_body: text}}
    assert text =~ "Fresh content"
  end

  test "a lost sender response blocks the run and never retries the outgoing email", %{form: form} do
    {_, run, first, _} = signup(form)
    message = queue(first)
    build = fn m -> {:ok, Swoosh.Email.new() |> Swoosh.Email.subject(m.subject)} end

    send = fn _, _ ->
      send(self(), :provider_accepted)
      {:error, :lost_response}
    end

    assert {:cancel, :uncertain} = WelcomeSequence.deliver(message, build, send)
    assert_received :provider_accepted
    assert Repo.reload!(run).status == :uncertain
    assert Repo.reload!(first).attempted_at
    assert Repo.aggregate(WelcomeStep, :count) == 1
    assert {:cancel, _} = WelcomeSequence.deliver(message, build, fn _, _ -> flunk("resend") end)
  end

  test "a crash after provider acceptance rolls back acknowledgement but keeps the committed attempt",
       %{form: form} do
    {_, run, first, _} = signup(form)
    message = queue(first)

    assert {:cancel, :interrupted} =
             WelcomeSequence.deliver(
               message,
               fn m -> {:ok, Swoosh.Email.new() |> Swoosh.Email.subject(m.subject)} end,
               fn _, _ ->
                 send(self(), :accepted_then_crashed)
                 raise "after handoff"
               end
             )

    assert_received :accepted_then_crashed
    assert Repo.reload!(first).status == :uncertain
    assert Repo.reload!(run).status == :uncertain
    assert is_nil(Repo.reload!(message).sent_at)
    assert {:cancel, _} = WelcomeSequence.deliver(message, fn _ -> flunk("rebuild") end)
    assert Repo.aggregate(WelcomeStep, :count) == 1
  end

  test "an interrupted sender claim is blocked on worker rescue without calling the provider", %{
    form: form
  } do
    {_, run, first, _} = signup(form)
    message = queue(first)
    Repo.update!(change(first, status: :sending, attempted_at: DateTime.utc_now(:second)))

    assert {:cancel, :uncertain} =
             DeliveryWorker.perform(%Oban.Job{args: %{"message_id" => message.id}})

    assert Repo.reload!(run).status == :uncertain
    refute_receive {:email, _}
  end

  test "HTTPS one-click headers and a real footer link cancel queued follow-ups", %{form: form} do
    old = Application.fetch_env!(:keila, KeilaWeb.Endpoint)
    configured = Keyword.put(old, :url, scheme: "https", host: "example.invalid", port: 443)
    Application.put_env(:keila, KeilaWeb.Endpoint, configured)
    KeilaWeb.Endpoint.config_change([{KeilaWeb.Endpoint, configured}], [])

    on_exit(fn ->
      Application.put_env(:keila, KeilaWeb.Endpoint, old)
      KeilaWeb.Endpoint.config_change([{KeilaWeb.Endpoint, old}], [])
    end)

    {contact, run, first, _} = signup(form)
    assert :ok = deliver(first)
    assert_receive {:email, email}
    assert email.headers["List-Unsubscribe-Post"] == "List-Unsubscribe=One-Click"

    link =
      email.headers["List-Unsubscribe"] |> String.trim_leading("<") |> String.trim_trailing(">")

    assert String.starts_with?(link, "https://")
    assert email.html_body =~ link
    assert email.text_body =~ link
    next = Repo.get_by!(WelcomeStep, run_id: run.id, position: 1) |> make_due()
    message = queue(next)

    conn = get(build_conn(), URI.parse(link).path)
    assert html_response(conn, 200) =~ "confirm"
    assert Repo.reload!(contact).status == :active
    conn = post(build_conn(), URI.parse(link).path, %{"List-Unsubscribe" => "One-Click"})
    assert html_response(conn, 200)
    assert Repo.reload!(contact).status == :unsubscribed
    assert Repo.reload!(next).status == :cancelled
    assert {:cancel, _} = DeliveryWorker.perform(%Oban.Job{args: %{"message_id" => message.id}})
    refute_receive {:email, _}
  end

  test "separate forms are independent, but project unsubscribe stops both", %{
    form: form,
    sender: sender,
    project: project
  } do
    {:ok, other} =
      Contacts.create_form(project.id, %{
        name: "Other form",
        sender_id: sender.id,
        field_settings: [%{field: :email, cast: true, required: true}],
        settings: %{captcha_required: false, double_opt_in_required: true, welcome_enabled: true},
        welcome_email: %{type: :markdown, subject: "Other welcome", text_body: "Other"},
        welcome_followups_enabled: true,
        welcome_followups: [followup("Other later", 60)]
      })

    {_, first_run, first, _} = signup(form)
    {_, other_run, other_first, _} = signup(other)
    assert Repo.reload!(first_run).status == :active
    assert Repo.reload!(other_run).status == :active
    {_, newer, _, _} = signup(form)
    assert Repo.reload!(first_run).status == :cancelled
    assert Repo.reload!(other_run).status == :active
    old_message = Repo.get_by!(Message, welcome_step_id: first.id)
    Keila.Mailings.unsubscribe_from_message(old_message.id)
    assert Repo.reload!(newer).status == :cancelled
    assert Repo.reload!(other_run).status == :cancelled
    assert {:cancel, _} = deliver(other_first)
    refute_receive {:email, _}
  end

  test "a removed template stops the run without sending or scheduling later steps", %{
    form: form,
    project: project
  } do
    template = insert!(:template, project_id: project.id)
    original = hd(form.welcome_followups)

    {:ok, form} =
      Contacts.update_form(form.id, %{
        welcome_followups: [
          %{
            id: original.id,
            delay_seconds: 10,
            email: %{
              id: original.email.id,
              type: :markdown,
              subject: "With template",
              text_body: "Body",
              template_id: template.id
            }
          }
        ]
      })

    {_, run, first, _} = signup(form)
    assert :ok = deliver(first)
    assert_receive {:email, _}
    next = Repo.get_by!(WelcomeStep, run_id: run.id, position: 1) |> make_due()
    Repo.delete!(template)
    assert {:cancel, :failed} = deliver(next)
    assert Repo.reload!(run).status == :failed
    assert Repo.aggregate(WelcomeStep, :count) == 2
    refute_receive {:email, _}
  end

  test "a direct disable followed by re-enable is rejected at the sending boundary", %{form: form} do
    {_, run, first, _} = signup(form)
    queue(first)
    # Even a caller bypassing the context's eager cancellation cannot evade the revision gate.
    form |> Contacts.Form.update_changeset(%{welcome_followups_enabled: false}) |> Repo.update!()
    updated = Contacts.get_form(form.id)

    updated
    |> Contacts.Form.update_changeset(%{welcome_followups_enabled: true})
    |> Repo.update!()

    assert {:cancel, :cancelled} = deliver(first)
    assert Repo.reload!(run).status == :cancelled
    refute_receive {:email, _}
  end

  test "hard bounce cancels pending work and invalid recipients never advance", %{form: form} do
    {contact, run, first, _} = signup(form)
    message = queue(first)
    Keila.Contacts.downgrade_contact_status(contact.id, :unreachable)
    assert Repo.reload!(run).status == :cancelled
    assert {:cancel, _} = DeliveryWorker.perform(%Oban.Job{args: %{"message_id" => message.id}})
    refute_receive {:email, _}
  end

  test "disabling or removing follow-ups cannot turn an old confirmation into a fresh signup", %{
    form: form
  } do
    {contact, run, first, params} = signup(form)
    Contacts.delete_form_params(params["form_params_id"])
    Keila.Contacts.update_contact_status(contact.id, :unsubscribed)

    {:ok, disabled} =
      Contacts.update_form(form.id, %{welcome_followups_enabled: false, welcome_followups: []})

    assert {:ok, unchanged} =
             Contacts.perform_form_action(disabled, Map.put(params, "email", contact.email))

    assert unchanged.status == :unsubscribed
    assert Repo.reload!(run).status == :cancelled
    assert Repo.aggregate(WelcomeRun, :count) == 1
    assert Repo.aggregate(from(m in Message, where: m.contact_id == ^contact.id), :count) == 1
    assert {:cancel, _} = deliver(first)
    refute_receive {:email, _}
  end

  test "forms without follow-ups still use the legacy welcome path", %{form: form} do
    {:ok, legacy} = Contacts.update_form(form.id, %{welcome_followups_enabled: false})

    {:ok, pending} =
      Contacts.create_form_params(legacy.id, %{"email" => "legacy@example.invalid"})

    params = %{
      "form_params_id" => pending.id,
      "double_opt_in_hmac" => Contacts.double_opt_in_hmac(legacy.id, pending.id)
    }

    assert {:ok, _} = Contacts.perform_form_action(legacy, Map.merge(pending.params, params))
    assert [] = Repo.all(WelcomeRun)

    assert %Message{welcome_step_id: nil, status: :ready, subject: "Welcome 1"} =
             Repo.one(Message)
  end
end
