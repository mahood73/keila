defmodule Keila.Contacts.WelcomeFollowup do
  use Ecto.Schema
  import Ecto.Changeset

  embedded_schema do
    # Seconds remain the backend representation; the form editor accepts whole days.
    field :delay_seconds, :integer
    field :delay_days, :integer, virtual: true
    embeds_one :email, Keila.Mailings.Email, on_replace: :update
  end

  def changeset(followup, params) do
    followup
    |> cast(params, [:id, :delay_seconds, :delay_days])
    |> cast_day_delay(params)
    |> validate_required([:delay_seconds])
    |> validate_number(:delay_seconds, greater_than: 0, less_than_or_equal_to: 31_536_000)
    |> cast_embed(:email, required: true)
  end

  defp cast_day_delay(changeset, params) do
    if Map.has_key?(params, "delay_days") or Map.has_key?(params, :delay_days) do
      changeset =
        changeset
        |> validate_required([:delay_days])
        |> validate_number(:delay_days, greater_than: 0, less_than_or_equal_to: 365)

      if changeset.valid?,
        do: put_change(changeset, :delay_seconds, get_field(changeset, :delay_days) * 86_400),
        else: changeset
    else
      changeset
    end
  end
end
