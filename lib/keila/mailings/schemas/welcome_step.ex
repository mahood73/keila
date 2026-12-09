defmodule Keila.Mailings.WelcomeStep do
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}

  schema "welcome_steps" do
    belongs_to :run, Keila.Mailings.WelcomeRun, type: :binary_id
    field :position, :integer

    field :status, Ecto.Enum,
      values: [:waiting, :prepared, :sending, :sent, :cancelled, :failed, :uncertain],
      default: :waiting

    field :due_at, :utc_datetime
    field :attempted_at, :utc_datetime
    field :accepted_at, :utc_datetime
    field :reason, :string
    timestamps(type: :utc_datetime)
  end
end
