defmodule Keila.Repo.Migrations.AddWelcomeSequences do
  use Ecto.Migration

  def change do
    alter table(:contacts_forms) do
      add :welcome_followups, :jsonb, default: "[]", null: false
      add :welcome_followups_enabled, :boolean, default: false, null: false
      add :welcome_sequence_revision, :integer, default: 0, null: false
    end

    create table(:welcome_runs, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :form_id, references(:contacts_forms, on_delete: :delete_all), null: false
      add :contact_id, references(:contacts, on_delete: :delete_all), null: false
      add :source_key, :string, null: false
      add :form_revision, :integer, null: false
      add :status, :string, default: "active", null: false
      add :reason, :string
      timestamps()
    end

    create unique_index(:welcome_runs, [:form_id, :source_key])
    create unique_index(:welcome_runs, [:form_id, :contact_id], where: "status = 'active'")

    create table(:welcome_steps, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :run_id, references(:welcome_runs, type: :uuid, on_delete: :delete_all), null: false
      add :position, :integer, null: false
      add :status, :string, default: "waiting", null: false
      add :due_at, :utc_datetime, null: false
      add :attempted_at, :utc_datetime
      add :accepted_at, :utc_datetime
      add :reason, :string
      timestamps()
    end

    create unique_index(:welcome_steps, [:run_id, :position])

    create unique_index(:welcome_steps, [:run_id],
             name: :welcome_steps_one_pending,
             where: "status IN ('waiting', 'prepared', 'sending')"
           )

    alter table(:messages) do
      add :welcome_step_id, references(:welcome_steps, type: :uuid, on_delete: :delete_all)
    end

    create unique_index(:messages, [:welcome_step_id])
  end
end
