defmodule ZaimuTomo.Matters.DocumentRelationship do
  @moduledoc """
  Directional, evidence-bearing relationship between two documents owned by
  the same user.

  Descriptive only: a relationship never alters accounting, payment, or
  tax-claim state.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias ZaimuTomo.Accounts.User
  alias ZaimuTomo.Documents.Document

  @relationship_types ~w(
    references
    corrects
    settles
    same_obligation_as
    duplicate_of
    payment_for
    supersedes
  )
  @sources ~w(machine user)
  @statuses ~w(suggested confirmed rejected superseded)

  @type_labels %{
    "references" => "References",
    "corrects" => "Corrects",
    "settles" => "Settles",
    "same_obligation_as" => "Same obligation as",
    "duplicate_of" => "Duplicate of",
    "payment_for" => "Payment for",
    "supersedes" => "Supersedes"
  }

  @type t :: %__MODULE__{}

  schema "document_relationships" do
    field :relationship_type, :string
    field :source, :string
    field :status, :string
    field :confidence, :float
    field :rationale, :string
    field :evidence, :map, default: %{}
    field :evidence_fingerprint, :string
    field :confirmed_at, :utc_datetime

    belongs_to :source_document, Document
    belongs_to :target_document, Document
    belongs_to :user, User

    timestamps(type: :utc_datetime)
  end

  @spec relationship_types() :: [String.t()]
  def relationship_types, do: @relationship_types

  @spec type_label(String.t() | nil) :: String.t()
  def type_label(type), do: Map.get(@type_labels, type, to_string(type || ""))

  @spec type_options() :: [{String.t(), String.t()}]
  def type_options, do: Enum.map(@relationship_types, &{type_label(&1), &1})

  @doc """
  Computes a deterministic fingerprint of the relationship's supporting
  evidence so a rejected machine suggestion is not resurfaced unless new
  evidence (different excerpts or signal) appears.
  """
  @spec fingerprint_evidence(map()) :: String.t()
  def fingerprint_evidence(evidence) when is_map(evidence) do
    canonical =
      %{
        "signal" => Map.get(evidence, "signal") || Map.get(evidence, :signal),
        "source_excerpt_ids" =>
          evidence
          |> get_list("source_excerpt_ids", :source_excerpt_ids)
          |> Enum.sort()
          |> Enum.uniq(),
        "target_excerpt_ids" =>
          evidence
          |> get_list("target_excerpt_ids", :target_excerpt_ids)
          |> Enum.sort()
          |> Enum.uniq(),
        "matched_value" => Map.get(evidence, "matched_value") || Map.get(evidence, :matched_value)
      }
      |> Jason.encode!()

    :crypto.hash(:sha256, canonical) |> Base.encode16(case: :lower)
  end

  defp get_list(map, str_key, atom_key) do
    case Map.get(map, str_key) || Map.get(map, atom_key) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  @doc false
  def changeset(relationship, attrs) do
    relationship
    |> cast(attrs, [
      :source_document_id,
      :target_document_id,
      :user_id,
      :relationship_type,
      :source,
      :status,
      :confidence,
      :rationale,
      :evidence,
      :evidence_fingerprint,
      :confirmed_at
    ])
    |> validate_required([
      :source_document_id,
      :target_document_id,
      :user_id,
      :relationship_type,
      :source,
      :status,
      :evidence
    ])
    |> validate_inclusion(:relationship_type, @relationship_types)
    |> validate_inclusion(:source, @sources)
    |> validate_inclusion(:status, @statuses)
    |> validate_length(:rationale, max: 1_000)
    |> validate_number(:confidence, greater_than_or_equal_to: 0.0, less_than_or_equal_to: 1.0)
    |> validate_no_self_link()
    |> maybe_put_evidence_fingerprint()
    |> unique_constraint(
      [:source_document_id, :target_document_id, :relationship_type, :source],
      name: :document_relationships_active_unique_index
    )
    |> foreign_key_constraint(:source_document_id)
    |> foreign_key_constraint(:target_document_id)
    |> foreign_key_constraint(:user_id)
    |> check_constraint(:target_document_id, name: :document_relationships_no_self_link_check)
    |> check_constraint(:relationship_type, name: :document_relationships_type_check)
    |> check_constraint(:source, name: :document_relationships_source_check)
    |> check_constraint(:status, name: :document_relationships_status_check)
  end

  defp validate_no_self_link(changeset) do
    source_id = get_field(changeset, :source_document_id)
    target_id = get_field(changeset, :target_document_id)

    if not is_nil(source_id) and source_id == target_id do
      add_error(changeset, :target_document_id, "cannot reference the same document")
    else
      changeset
    end
  end

  defp maybe_put_evidence_fingerprint(changeset) do
    case {get_field(changeset, :evidence_fingerprint), get_field(changeset, :evidence)} do
      {nil, evidence} when is_map(evidence) ->
        put_change(changeset, :evidence_fingerprint, fingerprint_evidence(evidence))

      _ ->
        changeset
    end
  end
end
