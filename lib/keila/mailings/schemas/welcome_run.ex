defmodule Keila.Mailings.WelcomeRun do
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}

  schema "welcome_runs" do
    belongs_to :form, Keila.Contacts.Form, type: Keila.Contacts.Form.Id
    belongs_to :contact, Keila.Contacts.Contact, type: Keila.Contacts.Contact.Id
    field :source_key, :string
    field :form_revision, :integer

    field :status, Ecto.Enum,
      values: [:active, :completed, :cancelled, :failed, :uncertain],
      default: :active

    field :reason, :string
    timestamps(type: :utc_datetime)
  end
end
