# Mounted only into the isolated acceptance container, never into production.
defmodule Keila.WelcomeProofFixture do
  import Ecto.Query
  alias Keila.{Contacts, Mailings, Projects, Repo}
  alias Keila.Mailings.{Message, WelcomeRun, WelcomeStep, WelcomeSequence}

  def call(%{"action" => "seed", "suffix" => suffix, "delay" => delay}) do
    user = Repo.get_by!(Keila.Auth.User, email: System.fetch_env!("KEILA_USER"))

    {:ok, project} =
      Projects.create_project(user.id, %{name: "Mark Hood Author isolated proof #{suffix}"})

    {:ok, sender} =
      Mailings.create_sender(project.id, %{
        name: "Isolated Mailpit",
        from_email: "proof@example.invalid",
        from_name: "Proof",
        config: %{
          type: "smtp",
          smtp_relay: "mail",
          smtp_port: 1025,
          smtp_auth_method: "none",
          smtp_tls_mode: "none"
        }
      })

    {:ok, form} = Contacts.create_empty_form(project.id)

    {:ok, form} =
      Contacts.update_form(form.id, %{
        name: "Private local welcome proof",
        sender_id: sender.id,
        settings: %{
          id: form.settings.id,
          captcha_required: false,
          double_opt_in_required: true,
          welcome_enabled: true
        },
        welcome_email: %{
          type: :markdown,
          subject: "Proof Welcome 1",
          text_body: "Hello {{ contact.first_name }}. [Unsubscribe]({{ unsubscribe_link }})"
        }
      })

    {:ok, form} =
      WelcomeSequence.configure(form.id, [
        %{
          delay_seconds: delay,
          email: %{
            type: :markdown,
            subject: "Proof Welcome 2",
            text_body:
              "Follow-up for {{ contact.first_name }}. [Unsubscribe]({{ unsubscribe_link }})"
          }
        }
      ])

    %{form_id: form.id, project_id: project.id}
  end

  def call(%{"action" => "state", "form_id" => form_id, "email" => email}) do
    form = Contacts.get_form(form_id)
    contact = Contacts.get_project_contact_by_email(form.project_id, email)

    runs =
      if contact do
        Repo.all(
          from(r in WelcomeRun, where: r.form_id == ^form_id and r.contact_id == ^contact.id)
        )
      else
        []
      end

    %{
      contact_status: contact && contact.status,
      campaigns:
        Repo.aggregate(
          from(c in Keila.Mailings.Campaign, where: c.project_id == ^form.project_id),
          :count
        ),
      runs:
        Enum.map(runs, fn run ->
          %{
            id: run.id,
            source: run.source_key,
            status: run.status,
            steps:
              Repo.all(from(s in WelcomeStep, where: s.run_id == ^run.id, order_by: s.position))
              |> Enum.map(fn step ->
                message = Repo.get_by(Message, welcome_step_id: step.id)

                %{
                  id: step.id,
                  position: step.position,
                  status: step.status,
                  due_at: step.due_at,
                  accepted_at: step.accepted_at,
                  message_id: message && message.id,
                  sent_at: message && message.sent_at
                }
              end)
          }
        end)
    }
  end

  def call(%{"action" => "kill_after_acceptance", "form_id" => form_id, "email" => email}) do
    form = Contacts.get_form(form_id)
    contact = Contacts.get_project_contact_by_email(form.project_id, email)
    run = Repo.get_by!(WelcomeRun, form_id: form_id, contact_id: contact.id, status: :active)
    step = Repo.get_by!(WelcomeStep, run_id: run.id, position: 1)
    :sys.suspend(Keila.Mailings.Scheduler)

    try do
      step |> Ecto.Changeset.change(due_at: DateTime.utc_now(:second)) |> Repo.update!()
      :ok = WelcomeSequence.prepare(step.id)

      message =
        Repo.get_by!(Message, welcome_step_id: step.id)
        |> Ecto.Changeset.change(status: :queued)
        |> Repo.update!()

      build = fn m ->
        {:ok,
         Swoosh.Email.new()
         |> Swoosh.Email.to(m.recipient_email)
         |> Swoosh.Email.subject(m.subject)
         |> Swoosh.Email.text_body(m.text_body)
         |> Swoosh.Email.html_body(m.html_body)}
      end

      {_pid, ref} =
        spawn_monitor(fn ->
          WelcomeSequence.deliver(message, build, fn outgoing, sender ->
            {:ok, _} = Keila.Mailer.deliver_with_sender(outgoing, sender)
            # Kill the worker process after real SMTP acceptance, before DB commit.
            Process.exit(self(), :kill)
          end)
        end)

      receive do
        {:DOWN, ^ref, :process, _, :killed} ->
          %{message_id: message.id, step_id: step.id}

        {:DOWN, ^ref, :process, _, reason} ->
          raise "Unexpected proof worker exit: #{inspect(reason)}"
      after
        30_000 -> raise "Proof worker did not exit"
      end
    after
      :sys.resume(Keila.Mailings.Scheduler)
    end
  end

  def call(%{"action" => "replay", "message_id" => message_id}) do
    Keila.Mailings.DeliveryWorker.new(%{message_id: message_id}) |> Oban.insert!()
    %{replayed: true}
  end
end
