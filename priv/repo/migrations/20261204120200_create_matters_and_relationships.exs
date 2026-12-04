defmodule ZaimuTomo.Repo.Migrations.CreateMattersAndRelationships do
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

  @relationship_types ~w(
    references
    corrects
    settles
    same_obligation_as
    duplicate_of
    payment_for
    supersedes
  )

  def change do
    role_list = Enum.map_join(@roles, ", ", &"'#{&1}'")
    rel_list = Enum.map_join(@relationship_types, ", ", &"'#{&1}'")

    create table(:financial_matters) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :kind, :string, null: false
      add :title, :string, size: 300, null: false
      add :subject_label, :string
      add :issuer, :string
      add :status, :string, null: false, default: "open"

      timestamps(type: :utc_datetime)
    end

    create index(:financial_matters, [:user_id, :status, :updated_at])
    create index(:financial_matters, [:user_id, :kind, :subject_label])

    create constraint(:financial_matters, :financial_matters_kind_check,
             check: "kind IN ('tax', 'insurance', 'utility', 'supplier', 'other')"
           )

    create constraint(:financial_matters, :financial_matters_status_check,
             check: "status IN ('open', 'settled', 'archived')"
           )

    create table(:matter_documents) do
      add :matter_id, references(:financial_matters, on_delete: :delete_all), null: false
      add :document_id, references(:documents, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :role, :string, null: false
      add :link_source, :string, null: false
      add :confidence, :float
      add :rationale, :string, size: 1000
      add :confirmed_at, :utc_datetime
      add :rejected_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    create unique_index(:matter_documents, [:matter_id, :document_id])
    create index(:matter_documents, [:user_id, :document_id])
    create index(:matter_documents, [:matter_id, :confirmed_at])

    create constraint(:matter_documents, :matter_documents_role_check,
             check: "role IN (#{role_list})"
           )

    create constraint(:matter_documents, :matter_documents_link_source_check,
             check: "link_source IN ('user', 'system_suggestion')"
           )

    create constraint(:matter_documents, :matter_documents_confirmed_rejected_check,
             check: "NOT (confirmed_at IS NOT NULL AND rejected_at IS NOT NULL)"
           )

    create constraint(:matter_documents, :matter_documents_confidence_check,
             check: "confidence IS NULL OR (confidence >= 0 AND confidence <= 1)"
           )

    create table(:document_relationships) do
      add :source_document_id, references(:documents, on_delete: :delete_all), null: false
      add :target_document_id, references(:documents, on_delete: :delete_all), null: false
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :relationship_type, :string, null: false
      add :source, :string, null: false
      add :status, :string, null: false
      add :confidence, :float
      add :rationale, :string, size: 1000
      add :evidence, :map, null: false, default: %{}
      add :evidence_fingerprint, :string
      add :confirmed_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    create constraint(:document_relationships, :document_relationships_no_self_link_check,
             check: "source_document_id <> target_document_id"
           )

    create constraint(:document_relationships, :document_relationships_type_check,
             check: "relationship_type IN (#{rel_list})"
           )

    create constraint(:document_relationships, :document_relationships_source_check,
             check: "source IN ('machine', 'user')"
           )

    create constraint(:document_relationships, :document_relationships_status_check,
             check: "status IN ('suggested', 'confirmed', 'rejected', 'superseded')"
           )

    create constraint(:document_relationships, :document_relationships_confidence_check,
             check: "confidence IS NULL OR (confidence >= 0 AND confidence <= 1)"
           )

    # Partial unique index for active rows so rejected/superseded history is
    # retained and genuinely new evidence can create a fresh machine suggestion.
    create unique_index(
             :document_relationships,
             [:source_document_id, :target_document_id, :relationship_type, :source],
             where: "status IN ('suggested', 'confirmed')",
             name: :document_relationships_active_unique_index
           )

    create index(:document_relationships, [:user_id, :source_document_id, :status])
    create index(:document_relationships, [:user_id, :target_document_id, :status])
  end
end
