defmodule ZaimuTomo.DocumentEvidence.DocumentText do
  @moduledoc """
  App-owned OCR source text for one extraction attempt.

  One row is persisted per `extracted_content` row whenever OCR succeeded, even
  when narrow invoice extraction failed (for example, tax letters or reminders
  without a payable amount). `document_id` is intentionally non-unique because
  a document may be reprocessed across attempts; the latest row with text is
  the effective source while earlier rows remain immutable for historical
  citations.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias ZaimuTomo.Accounts.User
  alias ZaimuTomo.DocumentEvidence.DocumentTextExcerpt
  alias ZaimuTomo.DocumentProcessing.ExtractedContent.ExtractedContent
  alias ZaimuTomo.Documents.Document

  @checksum_format ~r/\A[0-9a-f]{64}\z/

  @type t :: %__MODULE__{}

  schema "document_texts" do
    field :body, :string
    field :page_offsets, {:array, :integer}, default: []
    field :checksum, :string
    field :language, :string

    belongs_to :document, Document
    belongs_to :extracted_content, ExtractedContent
    belongs_to :user, User
    has_many :excerpts, DocumentTextExcerpt

    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(document_text, attrs) do
    document_text
    |> cast(attrs, [
      :document_id,
      :extracted_content_id,
      :user_id,
      :body,
      :page_offsets,
      :checksum,
      :language
    ])
    |> validate_required([
      :document_id,
      :extracted_content_id,
      :user_id,
      :body,
      :page_offsets,
      :checksum
    ])
    |> validate_format(:checksum, @checksum_format,
      message: "must be a 64-character lowercase SHA-256 hex digest"
    )
    |> validate_page_offsets()
    |> unique_constraint(:extracted_content_id)
    |> foreign_key_constraint(:document_id)
    |> foreign_key_constraint(:extracted_content_id)
    |> foreign_key_constraint(:user_id)
  end

  defp validate_page_offsets(changeset) do
    validate_change(changeset, :page_offsets, fn :page_offsets, offsets ->
      if is_list(offsets) and Enum.all?(offsets, &(is_integer(&1) and &1 >= 0)) and
           offsets == Enum.sort(offsets) do
        []
      else
        [page_offsets: "must be a sorted list of non-negative byte offsets"]
      end
    end)
  end
end
