defmodule ZaimuTomo.DocumentEvidence.DocumentTextExcerpt do
  @moduledoc """
  A deterministic, page-bounded slice of a `DocumentText` record used for
  citations and bounded prompt assembly.

  `start_offset` and `end_offset` are 0-based UTF-8 byte offsets into the
  owning `document_texts.body` aligned on UTF-8 codepoint boundaries, so
  `:binary.part(text.body, excerpt.start_offset, excerpt.end_offset - excerpt.start_offset)`
  equals `excerpt.body`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias ZaimuTomo.DocumentEvidence.DocumentText

  @max_excerpt_bytes 4_000

  @type t :: %__MODULE__{}

  schema "document_text_excerpts" do
    field :position, :integer
    field :page_number, :integer
    field :start_offset, :integer
    field :end_offset, :integer
    field :body, :string
    field :token_estimate, :integer

    belongs_to :document_text, DocumentText

    timestamps(type: :utc_datetime)
  end

  @doc "Maximum byte length allowed for a single persisted excerpt."
  @spec max_excerpt_bytes() :: pos_integer()
  def max_excerpt_bytes, do: @max_excerpt_bytes

  @doc false
  def changeset(excerpt, attrs) do
    excerpt
    |> cast(attrs, [
      :document_text_id,
      :position,
      :page_number,
      :start_offset,
      :end_offset,
      :body,
      :token_estimate
    ])
    |> validate_required([
      :document_text_id,
      :position,
      :page_number,
      :start_offset,
      :end_offset,
      :body,
      :token_estimate
    ])
    |> validate_number(:position, greater_than_or_equal_to: 0)
    |> validate_number(:page_number, greater_than_or_equal_to: 1)
    |> validate_number(:start_offset, greater_than_or_equal_to: 0)
    |> validate_number(:token_estimate, greater_than: 0)
    |> validate_offset_span()
    |> validate_body_bounds()
    |> unique_constraint([:document_text_id, :position])
    |> foreign_key_constraint(:document_text_id)
    |> check_constraint(:position, name: :document_text_excerpts_position_check)
    |> check_constraint(:page_number, name: :document_text_excerpts_page_number_check)
    |> check_constraint(:end_offset, name: :document_text_excerpts_offsets_check)
    |> check_constraint(:token_estimate, name: :document_text_excerpts_token_estimate_check)
  end

  defp validate_offset_span(changeset) do
    start_offset = get_field(changeset, :start_offset)
    end_offset = get_field(changeset, :end_offset)

    if is_integer(start_offset) and is_integer(end_offset) and end_offset <= start_offset do
      add_error(changeset, :end_offset, "must be greater than start_offset")
    else
      changeset
    end
  end

  defp validate_body_bounds(changeset) do
    body = get_field(changeset, :body)

    cond do
      not is_binary(body) ->
        changeset

      String.trim(body) == "" ->
        add_error(changeset, :body, "cannot be blank")

      byte_size(body) > @max_excerpt_bytes ->
        add_error(changeset, :body, "exceeds maximum size of #{@max_excerpt_bytes} bytes")

      true ->
        changeset
    end
  end
end
