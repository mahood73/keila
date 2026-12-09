defmodule Keila.Mailings.WelcomeSequenceWorker do
  use Oban.Worker,
    queue: :mailer,
    unique: [period: :infinity, states: [:available, :scheduled, :executing], keys: [:step_id]]

  @impl true
  def perform(%Oban.Job{args: %{"step_id" => id}}) do
    Keila.Mailings.WelcomeSequence.prepare(id)
  end
end
