defmodule ZaimuTomo.Repo.Migrations.CreateDocumentInterpretations do
  use Ecto.Migration

  @roles ~w(
    tax_assessment
    provisional_tax_bill
    reconciliation
    reminder
    credit_note
    payment_confirmation
    invoice
    correspondence
    other
  )

  def change do
    role_list = Enum.map_join(@roles, ", ", &"'#{&1}'")

    create table(:document_interpretations) do
      add :document_id, references(:documents, on_delete: :delete_all), null: false
      add :document_text_id, references(:document_texts, on_delete: :nilify_all)
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :source, :string, null: false
      add :status, :string, null: false
      add :document_role, :string
      add :document_date, :date
      add :issuer, :string
      add :subject_label, :string
      add :reference_numbers, :jsonb, null: false, default: fragment("'[]'::jsonb")
      add :periods, :jsonb, null: false, default: fragment("'[]'::jsonb")
      add :obligations, :jsonb, null: false, default: fragment("'[]'::jsonb")
      add :confidence, :float
      add :error_details, :map
      add :model_metadata, :map

      timestamps(type: :utc_datetime)
    end

    create index(:document_interpretations, [:user_id, :document_id, :source, :inserted_at],
             name: :document_interpretations_lookup_idx
           )

    create index(:document_interpretations, [:user_id, :document_role])

    create constraint(:document_interpretations, :document_interpretations_source_check,
             check: "source IN ('machine', 'user')"
           )

    create constraint(:document_interpretations, :document_interpretations_status_check,
             check: "status IN ('pending', 'ready', 'failed', 'superseded')"
           )

    create constraint(:document_interpretations, :document_interpretations_role_check,
             check: "document_role IS NULL OR document_role IN (#{role_list})"
           )

    create constraint(:document_interpretations, :document_interpretations_confidence_check,
             check: "confidence IS NULL OR (confidence >= 0 AND confidence <= 1)"
           )
  end
end
