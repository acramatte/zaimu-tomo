defmodule ZaimuTomo.Repo.Migrations.AddJournalEntryMandatoryKindGuard do
  use Ecto.Migration

  # `mandatory_kind` is chosen when the entry is posted and recorded in the
  # `journal_entry_posted` event, so a posted entry keeps it for every writer.
  # Reported as a check violation named
  # `journal_entries_mandatory_kind_immutable_check`, so Ecto reads it as a
  # constraint.
  def change do
    execute(
      """
      CREATE FUNCTION journal_entries_guard_mandatory_kind() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'journal entry % mandatory kind cannot change once posted', OLD.id
          USING ERRCODE = 'check_violation',
                TABLE = 'journal_entries',
                CONSTRAINT = 'journal_entries_mandatory_kind_immutable_check';
      END;
      $$ LANGUAGE plpgsql
      """,
      "DROP FUNCTION journal_entries_guard_mandatory_kind()"
    )

    execute(
      """
      CREATE TRIGGER journal_entries_guard_mandatory_kind
      BEFORE UPDATE ON journal_entries
      FOR EACH ROW
      WHEN (OLD.status = 'posted'
            AND OLD.mandatory_kind IS DISTINCT FROM NEW.mandatory_kind)
      EXECUTE FUNCTION journal_entries_guard_mandatory_kind()
      """,
      "DROP TRIGGER journal_entries_guard_mandatory_kind ON journal_entries"
    )
  end
end
