defmodule ZaimuTomo.Repo.Migrations.CreatePayslips do
  use Ecto.Migration

  # Payslips follow the statements pattern: the upload fields are set once,
  # and only `Payslips.ExtractJob` writes the read figures, `extracted_at`,
  # and `failure_code`. The triggers enforce the parts of that rule a check
  # constraint cannot see, for every writer.
  def up do
    create table(:payslips) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :filename, :string, null: false
      add :object_key, :string, null: false
      add :content_sha256, :string, size: 64, null: false
      add :extracted_at, :utc_datetime
      add :employer, :string
      add :month, :date
      add :currency, :string, size: 3
      add :gross_cents, :integer
      add :social_contributions_cents, :integer
      add :withholding_tax_cents, :integer
      add :net_paid_cents, :integer
      add :failure_code, :string

      timestamps(type: :utc_datetime)
    end

    create index(:payslips, [:user_id])
    create unique_index(:payslips, [:object_key])
    create unique_index(:payslips, [:user_id, :content_sha256])
    create unique_index(:payslips, [:id, :user_id], name: :payslips_id_user_id_index)

    create constraint(:payslips, :payslips_extracted_figures,
             check: """
             (extracted_at IS NULL
               AND employer IS NULL AND month IS NULL AND currency IS NULL
               AND gross_cents IS NULL AND social_contributions_cents IS NULL
               AND withholding_tax_cents IS NULL AND net_paid_cents IS NULL)
             OR (extracted_at IS NOT NULL
               AND employer IS NOT NULL AND month IS NOT NULL AND currency IS NOT NULL
               AND gross_cents >= 0 AND social_contributions_cents >= 0
               AND withholding_tax_cents >= 0 AND net_paid_cents IS NOT NULL
               AND month = date_trunc('month', month)::date)
             """
           )

    create constraint(:payslips, :payslips_failure_code_not_empty,
             check: "failure_code IS NULL OR failure_code <> ''"
           )

    create constraint(:payslips, :payslips_object_key_prefix,
             check: "object_key LIKE 'payslips/%'"
           )

    create constraint(:payslips, :payslips_content_sha256_format,
             check: "content_sha256 ~ '^[0-9a-f]{64}$'"
           )

    create constraint(:payslips, :payslips_currency_format,
             check: "currency IS NULL OR currency ~ '^[A-Z]{3}$'"
           )

    execute("""
    CREATE FUNCTION payslips_guard_initial_state() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'payslip cannot start with extracted_at or failure_code set'
        USING ERRCODE = 'check_violation',
              TABLE = 'payslips',
              CONSTRAINT = 'payslips_initial_state_check';
    END;
    $$ LANGUAGE plpgsql
    """)

    execute("""
    CREATE TRIGGER payslips_guard_initial_state
    BEFORE INSERT ON payslips
    FOR EACH ROW
    WHEN (NEW.extracted_at IS NOT NULL OR NEW.failure_code IS NOT NULL)
    EXECUTE FUNCTION payslips_guard_initial_state()
    """)

    execute("""
    CREATE FUNCTION payslips_guard_invariants() RETURNS trigger AS $$
    BEGIN
      IF OLD.user_id IS DISTINCT FROM NEW.user_id
         OR OLD.object_key IS DISTINCT FROM NEW.object_key
         OR OLD.content_sha256 IS DISTINCT FROM NEW.content_sha256 THEN
        RAISE EXCEPTION 'payslip % upload identity cannot change', OLD.id
          USING ERRCODE = 'check_violation',
                TABLE = 'payslips',
                CONSTRAINT = 'payslips_upload_immutable_check';
      END IF;

      IF OLD.extracted_at IS NOT NULL AND NEW.extracted_at IS NULL THEN
        RAISE EXCEPTION 'payslip % extracted_at cannot be cleared once set', OLD.id
          USING ERRCODE = 'check_violation',
                TABLE = 'payslips',
                CONSTRAINT = 'payslips_extracted_at_monotonic_check';
      END IF;

      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql
    """)

    execute("""
    CREATE TRIGGER payslips_guard_invariants
    BEFORE UPDATE ON payslips
    FOR EACH ROW
    EXECUTE FUNCTION payslips_guard_invariants()
    """)

    create unique_index(:oban_jobs, ["(args->>'payslip_id')"],
             name: :oban_jobs_one_live_extract_job_per_payslip,
             where:
               "worker = 'ZaimuTomo.Payslips.ExtractJob' " <>
                 "AND state IN ('available', 'scheduled', 'executing', 'retryable')"
           )

    # An income month confirmed from a payslip points back at it. The pair
    # with user_id keeps the payslip the same user's; deleting the payslip
    # keeps the confirmed figures and only drops the link.
    alter table(:income_records) do
      add :payslip_id, :bigint
    end

    execute("""
    ALTER TABLE income_records
      ADD CONSTRAINT income_records_payslip_id_fkey
      FOREIGN KEY (payslip_id, user_id)
      REFERENCES payslips (id, user_id)
      ON DELETE SET NULL (payslip_id)
    """)

    create unique_index(:income_records, [:payslip_id])
  end

  def down do
    drop index(:income_records, [:payslip_id])
    execute("ALTER TABLE income_records DROP CONSTRAINT income_records_payslip_id_fkey")

    alter table(:income_records) do
      remove :payslip_id
    end

    drop index(:oban_jobs, ["(args->>'payslip_id')"],
           name: :oban_jobs_one_live_extract_job_per_payslip
         )

    execute("DROP TRIGGER payslips_guard_invariants ON payslips")
    execute("DROP FUNCTION payslips_guard_invariants()")
    execute("DROP TRIGGER payslips_guard_initial_state ON payslips")
    execute("DROP FUNCTION payslips_guard_initial_state()")

    drop table(:payslips)
  end
end
