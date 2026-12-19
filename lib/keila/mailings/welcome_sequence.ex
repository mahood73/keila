defmodule Keila.Mailings.WelcomeSequence do
  @moduledoc """
  Opt-in, form-owned welcome runs. Sender handoff is guarded by a committed
  attempt record: a rescued job must never guess that an interrupted send failed.
  The backend proof deliberately supports double-opt-in forms only.
  """
  use Keila.Repo
  require Logger
  alias Keila.Contacts.{Contact, Form, FormParams}
  alias Keila.Mailings.{Message, WelcomeMessage, WelcomeRun, WelcomeStep, WelcomeSequenceWorker}

  def configured?(%Form{} = form),
    do: form.welcome_followups_enabled and form.welcome_followups != []

  @doc false
  def handles_confirmation?(form, source_key) do
    configured?(form) or
      Repo.exists?(
        from(r in WelcomeRun,
          where: r.form_id == ^form.id and r.source_key == ^source_key
        )
      )
  end

  def enabled?(form),
    do:
      configured?(form) and form.settings.welcome_enabled and
        form.settings.double_opt_in_required and not is_nil(form.sender_id)

  @doc "Backend-only configuration. Delays are seconds; the later editor converts days."
  def configure(form_id, followups, opts \\ []) do
    Keila.Contacts.update_form(form_id, %{
      welcome_followups: followups,
      welcome_followups_enabled: Keyword.get(opts, :enabled, true)
    })
  end

  @doc false
  def confirm(form, params, save_contact) do
    key = params["form_params_id"] || params[:form_params_id]
    hmac = params["double_opt_in_hmac"] || params[:double_opt_in_hmac]

    Repo.transaction(fn ->
      form = Repo.one!(from(f in Form, where: f.id == ^form.id, lock: "FOR UPDATE"))

      if not is_binary(hmac) or not Keila.Contacts.valid_double_opt_in_hmac?(hmac, form.id, key) do
        Repo.rollback(confirmation_error(form))
      end

      case Repo.get_by(WelcomeRun, form_id: form.id, source_key: key) do
        %WelcomeRun{contact_id: contact_id} ->
          # In particular, a replay must not reactivate a later-unsubscribed contact.
          Repo.get!(Contact, contact_id)

        nil ->
          pending =
            Repo.one(
              from(p in FormParams,
                where: p.id == ^key and p.form_id == ^form.id,
                lock: "FOR UPDATE"
              )
            )

          if is_nil(pending) or DateTime.compare(pending.expires_at, now()) != :gt do
            Repo.rollback(confirmation_error(form))
          end

          accepted =
            pending.params
            |> Map.put("form_params_id", key)
            |> Map.put("double_opt_in_hmac", hmac)

          case save_contact.(form, accepted) do
            {:ok, %Contact{} = contact} ->
              if enabled?(form) do
                cancel_runs(
                  from(r in WelcomeRun,
                    where: r.form_id == ^form.id and r.contact_id == ^contact.id
                  ),
                  "new_signup"
                )

                run =
                  Repo.insert!(%WelcomeRun{
                    form_id: form.id,
                    contact_id: contact.id,
                    source_key: key,
                    form_revision: form.welcome_sequence_revision
                  })

                step = Repo.insert!(%WelcomeStep{run_id: run.id, position: 0, due_at: now()})
                reserve(step, contact, form)
              else
                # A concurrent disable can leave Welcome 1 enabled without follow-ups.
                if form.settings.welcome_enabled and form.sender_id,
                  do: WelcomeMessage.deliver(contact.id, form.id)
              end

              contact

            {:error, changeset} ->
              Repo.rollback(changeset)
          end
      end
    end)
  end

  defp confirmation_error(form) do
    %Contact{}
    |> change(project_id: form.project_id)
    |> add_error(:double_opt_in, "Confirmation is invalid or expired")
  end

  @doc false
  def form_changed(old, updated) do
    if old.welcome_sequence_revision != updated.welcome_sequence_revision do
      cancel_runs(from(r in WelcomeRun, where: r.form_id == ^old.id), "form_changed")
    end

    :ok
  end

  @doc false
  def cancel_contact(contact_id) do
    Repo.transaction(fn ->
      cancel_runs(
        from(r in WelcomeRun, where: r.contact_id == ^contact_id),
        "subscription_stopped"
      )
    end)

    :ok
  end

  # Restore current unsubscribe intent even when this old link was already used
  # before a new enrolment. Do not change the legacy path for contacts without runs.
  @doc false
  def unsubscribe_message(message_id) do
    with %Message{contact_id: contact_id} when not is_nil(contact_id) <-
           Repo.get(Message, message_id),
         true <- Repo.exists?(from(r in WelcomeRun, where: r.contact_id == ^contact_id)) do
      Keila.Contacts.update_contact_status(contact_id, :unsubscribed)
    end

    :ok
  end

  defp cancel_runs(query, reason) do
    {_, ids} =
      query
      |> where([r], r.status in [:active, :uncertain])
      |> select([r], r.id)
      |> Repo.update_all(set: [status: :cancelled, reason: reason, updated_at: now()])

    {_, steps} =
      from(s in WelcomeStep,
        where: s.run_id in ^ids and s.status in [:waiting, :prepared],
        select: s.id
      )
      |> Repo.update_all(set: [status: :cancelled, reason: reason, updated_at: now()])

    from(m in Message,
      where: m.welcome_step_id in ^steps and m.status in [:unrendered, :ready, :queued]
    )
    |> Repo.update_all(set: [status: :failed, failed_at: now(), updated_at: now()])

    from(j in Oban.Job,
      where:
        j.worker == "Keila.Mailings.WelcomeSequenceWorker" and
          fragment("?->>'step_id'", j.args) in ^steps
    )
    |> Oban.cancel_all_jobs()

    :ok
  end

  @doc false
  def prepare(step_id) do
    Repo.transaction(fn ->
      case lock_context(step_id) do
        nil ->
          {:cancel, :not_found}

        {form, contact, run, step} ->
          cond do
            step.status != :waiting ->
              :ok

            not eligible?(form, contact, run) ->
              stop(run, step, :cancelled, "not_eligible")

            DateTime.compare(step.due_at, now()) == :gt ->
              {:snooze, max(1, DateTime.diff(step.due_at, now()))}

            true ->
              reserve(step, contact, form)
          end
      end
    end)
    |> transaction_result()
  end

  defp reserve(step, contact, form) do
    case WelcomeMessage.reserve(contact, form, step.id) do
      {:ok, _message} ->
        step |> change(status: :prepared) |> Repo.update!()
        :ok

      {:error, _} ->
        stop(Repo.get!(WelcomeRun, step.run_id), step, :failed, "message_preparation_failed")
    end
  end

  @doc false
  def deliver(message, build_email, send_email \\ &Keila.Mailer.deliver_with_sender/2) do
    case claim(message, build_email) do
      {:ok, {prepared, email}} -> handoff(prepared, email, send_email)
      {:cancel, _} = cancelled -> cancelled
      other -> other
    end
  rescue
    error ->
      interrupted(message.welcome_step_id)

      Logger.error(
        "Welcome step #{message.welcome_step_id}: interrupted #{inspect(error.__struct__)}"
      )

      {:cancel, :interrupted}
  catch
    _kind, _reason ->
      interrupted(message.welcome_step_id)
      {:cancel, :interrupted}
  end

  defp claim(message, build_email) do
    Repo.transaction(fn ->
      case lock_context(message.welcome_step_id) do
        nil ->
          {:cancel, :not_found}

        {form, contact, run, step} ->
          cond do
            step.status == :sending ->
              stop(run, step, :uncertain, "unresolved_handoff")

            step.status != :prepared ->
              {:cancel, step.status}

            not eligible?(form, contact, run) ->
              stop(run, step, :cancelled, "not_eligible")

            DateTime.compare(step.due_at, now()) == :gt ->
              {:cancel, :not_due}

            true ->
              current = Repo.get!(Message, message.id)
              email = step_email(form, step.position)

              with :ok <- ensure_template(email, form.project_id),
                   {:ok, prepared} <- WelcomeMessage.refresh(current, contact, form, email),
                   {:ok, outgoing} <- build_email.(prepared) do
                # Commit BEFORE any provider call. If the process disappears, a replay
                # sees :sending and blocks instead of handing off a second email.
                step |> change(status: :sending, attempted_at: now()) |> Repo.update!()
                prepared = Repo.preload(prepared, [sender: :shared_sender], force: true)

                outgoing =
                  Swoosh.Email.header(
                    outgoing,
                    "Message-ID",
                    "<welcome-#{step.id}@#{message_domain(form)}>"
                  )

                {:ok, {prepared, outgoing}}
              else
                _ -> stop(run, step, :failed, "rendering_or_address_error")
              end
          end
      end
    end)
    |> transaction_result()
  end

  defp handoff(message, email, send_email) do
    Repo.transaction(fn ->
      case lock_context(message.welcome_step_id) do
        {form, contact, run, %WelcomeStep{status: :sending} = step} ->
          if eligible?(form, contact, run) do
            # Hold these locks through handoff: cancellation either wins before the
            # provider call, or observes an already-started handoff. The attempt marker
            # belongs to the PREVIOUS committed transaction and survives this rollback.
            case send_email.(email, message.sender) do
              {:ok, receipt} -> accepted(message, form, contact, run, step, receipt, now())
              {:error, :invalid_email} -> stop(run, step, :failed, "invalid_email")
              {:error, _} -> stop(run, step, :uncertain, "sender_result_unknown")
              _ -> stop(run, step, :uncertain, "sender_result_unknown")
            end
          else
            stop(run, step, :cancelled, "not_eligible")
          end

        _ ->
          {:cancel, :not_pending}
      end
    end)
    |> transaction_result()
  end

  defp accepted(message, form, _contact, run, step, receipt, accepted_at) do
    message
    |> Message.changeset(%{status: :sent, sent_at: accepted_at, receipt: receipt_id(receipt)})
    |> Repo.update!()

    step |> change(status: :sent, accepted_at: accepted_at) |> Repo.update!()

    case Enum.at(form.welcome_followups, step.position) do
      nil ->
        run |> change(status: :completed) |> Repo.update!()

      followup ->
        next =
          Repo.insert!(%WelcomeStep{
            run_id: run.id,
            position: step.position + 1,
            due_at: DateTime.add(accepted_at, followup.delay_seconds, :second)
          })

        WelcomeSequenceWorker.new(%{step_id: next.id}, scheduled_at: next.due_at)
        |> Oban.insert!()
    end

    :ok
  end

  defp interrupted(step_id) do
    Repo.transaction(fn ->
      case lock_context(step_id) do
        {_, _, run, step} when step.status in [:prepared, :sending] ->
          status = if step.status == :sending, do: :uncertain, else: :failed
          stop(run, step, status, "interrupted")

        _ ->
          :ok
      end
    end)
  end

  defp stop(run, step, status, reason) do
    # A concurrent cancellation stays cancelled; its attempted message may still
    # need an uncertainty marker for investigation.
    if run.status == :active, do: run |> change(status: status, reason: reason) |> Repo.update!()
    step |> change(status: status, reason: reason) |> Repo.update!()

    from(m in Message, where: m.welcome_step_id == ^step.id and m.status != :sent)
    |> Repo.update_all(set: [status: :failed, failed_at: now(), updated_at: now()])

    Logger.warning("Welcome run #{run.id} step #{step.position}: #{status} (#{reason})")
    {:cancel, status}
  end

  # All preparation/delivery paths lock form -> contact -> run -> step.
  defp lock_context(step_id) do
    with %WelcomeStep{} = initial <- Repo.get(WelcomeStep, step_id),
         %WelcomeRun{} = owner <- Repo.get(WelcomeRun, initial.run_id),
         %Form{} = form <-
           Repo.one(from(f in Form, where: f.id == ^owner.form_id, lock: "FOR UPDATE")),
         %Contact{} = contact <-
           Repo.one(from(c in Contact, where: c.id == ^owner.contact_id, lock: "FOR UPDATE")),
         %WelcomeRun{} = run <-
           Repo.one(from(r in WelcomeRun, where: r.id == ^owner.id, lock: "FOR UPDATE")),
         %WelcomeStep{} = step <-
           Repo.one(from(s in WelcomeStep, where: s.id == ^step_id, lock: "FOR UPDATE")) do
      {form, contact, run, step}
    else
      _ -> nil
    end
  end

  defp eligible?(form, contact, run) do
    run.status == :active and contact.status == :active and not is_nil(contact.double_opt_in_at) and
      enabled?(form) and form.welcome_sequence_revision == run.form_revision
  end

  defp step_email(form, 0), do: form.welcome_email
  defp step_email(form, position), do: Enum.at(form.welcome_followups, position - 1).email

  defp ensure_template(nil, _), do: :ok
  defp ensure_template(%{template_id: nil}, _), do: :ok

  defp ensure_template(%{template_id: id}, project_id) do
    if Keila.Templates.get_project_template(project_id, id),
      do: :ok,
      else: {:error, :missing_template}
  end

  defp message_domain(form) do
    sender = Keila.Mailings.get_sender(form.sender_id)
    sender.from_email |> String.split("@") |> List.last()
  end

  defp receipt_id(%{id: id}), do: id
  defp receipt_id(receipt) when is_binary(receipt), do: receipt
  defp receipt_id(_), do: nil
  defp now, do: DateTime.utc_now(:second)
  defp transaction_result({:ok, result}), do: result
  defp transaction_result({:error, reason}), do: {:cancel, reason}
end
