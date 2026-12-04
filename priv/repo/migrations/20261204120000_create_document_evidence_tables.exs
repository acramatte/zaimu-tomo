defmodule ZaimuTomo.Repo.Migrations.CreateDocumentEvidenceTables do
  use Ecto.Migration

  def up do
    execute "CREATE EXTENSION IF NOT EXISTS unaccent"

    # PostgreSQL's built-in unaccent(text) is STABLE because it resolves the
    # default dictionary via search_path. Specifying the dictionary explicitly
    # makes it safe to mark IMMUTABLE for stored generated tsvector columns.
    execute """
    CREATE OR REPLACE FUNCTION zaimu_unaccent(text)
    RETURNS text
    LANGUAGE sql
    IMMUTABLE
    PARALLEL SAFE
    STRICT
    AS $$
      SELECT public.unaccent('public.unaccent', $1)
    $$
    """

    create table(:document_texts) do
      add :document_id, references(:documents, on_delete: :delete_all), null: false

      add :extracted_content_id, references(:extracted_content, on_delete: :delete_all),
        null: false

      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :body, :text, null: false
      add :page_offsets, {:array, :integer}, null: false, default: []
      add :checksum, :string, null: false
      add :language, :string

      timestamps(type: :utc_datetime)
    end

    execute """
    ALTER TABLE document_texts
    ADD COLUMN search_vector tsvector
    GENERATED ALWAYS AS (to_tsvector('simple', zaimu_unaccent(body))) STORED
    """

    create unique_index(:document_texts, [:extracted_content_id])
    create index(:document_texts, [:user_id, :document_id])

    execute """
    CREATE INDEX document_texts_search_vector_gin_idx
    ON document_texts USING GIN (search_vector)
    """

    create table(:document_text_excerpts) do
      add :document_text_id, references(:document_texts, on_delete: :delete_all), null: false
      add :position, :integer, null: false
      add :page_number, :integer, null: false
      add :start_offset, :integer, null: false
      add :end_offset, :integer, null: false
      add :body, :text, null: false
      add :token_estimate, :integer, null: false

      timestamps(type: :utc_datetime)
    end

    create unique_index(:document_text_excerpts, [:document_text_id, :position])

    create constraint(:document_text_excerpts, :document_text_excerpts_position_check,
             check: "position >= 0"
           )

    create constraint(:document_text_excerpts, :document_text_excerpts_page_number_check,
             check: "page_number >= 1"
           )

    create constraint(:document_text_excerpts, :document_text_excerpts_offsets_check,
             check: "start_offset >= 0 AND end_offset > start_offset"
           )

    create constraint(:document_text_excerpts, :document_text_excerpts_token_estimate_check,
             check: "token_estimate > 0"
           )
  end

  def down do
    drop table(:document_text_excerpts)
    drop table(:document_texts)
    execute "DROP FUNCTION IF EXISTS zaimu_unaccent(text)"
  end
end
