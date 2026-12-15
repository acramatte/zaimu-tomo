defmodule ZaimuTomo.Repo.Migrations.AddMandatoryKindToJournalEntries do
  use Ecto.Migration

  def change do
    alter table(:journal_entries) do
      add :mandatory_kind, :string
    end

    create constraint(:journal_entries, :journal_entries_mandatory_kind_check,
             check:
               "mandatory_kind IS NULL OR mandatory_kind IN ('tax', 'health_basic', 'social')"
           )
  end
end
