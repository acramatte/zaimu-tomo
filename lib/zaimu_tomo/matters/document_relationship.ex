defmodule ZaimuTomo.Matters.DocumentRelationship do
  @moduledoc """
  Directional, evidence-bearing relationship between two documents owned by
  the same user.

  Sole writer of `document_relationships.status` (`suggested`, `confirmed`,
  `rejected`), backed by PostgreSQL `BEFORE INSERT` and `BEFORE UPDATE`
  triggers. Descriptive only: a relationship never alters accounting, payment,
  or tax-claim state.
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
  @statuses ~w(suggested confirmed rejected)

  @outgoing_labels %{
    "references" => "References",
    "corrects" => "Corrects",
    "settles" => "Settles",
    "same_obligation_as" => "Same obligation as",
    "duplicate_of" => "Duplicate of",
    "payment_for" => "Payment for",
    "supersedes" => "Supersedes"
  }

  @incoming_labels %{
    "references" => "Referenced by",
    "corrects" => "Corrected by",
    "settles" => "Settled by",
    "same_obligation_as" => "Same obligation as",
    "duplicate_of" => "Duplicated by",
    "payment_for" => "Paid by",
    "supersedes" => "Superseded by"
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

  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @spec type_label(String.t() | nil) :: String.t()
  def type_label(type), do: Map.get(@outgoing_labels, type, to_string(type || ""))

  @doc """
  Direction-aware human label from `current_document_id`'s perspective.

  When `current_document_id == rel.source_document_id` (`A -> B` shown on `A`),
  renders active voice (`"Supersedes"`, `"Payment for"`, `"Corrects"`). When
  `current_document_id == rel.target_document_id` (`A -> B` shown on `B`),
  renders inverse voice (`"Superseded by"`, `"Paid by"`, `"Corrected by"`).
  """
  @spec label_for(t(), integer()) :: String.t()
  def label_for(%__MODULE__{target_document_id: current_id, relationship_type: type}, current_id) do
    Map.get(@incoming_labels, type, type_label(type))
  end

  def label_for(%__MODULE__{relationship_type: type}, _current_id) do
    type_label(type)
  end

  @spec type_options() :: [{String.t(), String.t()}]
  def type_options, do: Enum.map(@relationship_types, &{type_label(&1), &1})

  @doc """
  Computes a deterministic content-derived fingerprint of the relationship's
  supporting evidence (`signal` + `matched_value`) so re-OCR (which generates
  fresh excerpt row IDs) never resurrects a rejected suggestion unless a
  genuinely new signal or matched value appears.
  """
  @spec fingerprint_evidence(map()) :: String.t()
  def fingerprint_evidence(evidence) when is_map(evidence) do
    signal =
      (Map.get(evidence, "signal") || Map.get(evidence, :signal))
      |> normalize_fingerprint_part()

    matched_value =
      (Map.get(evidence, "matched_value") || Map.get(evidence, :matched_value))
      |> normalize_fingerprint_part()

    canonical = Jason.encode!([signal, matched_value])

    :crypto.hash(:sha256, canonical) |> Base.encode16(case: :lower)
  end

  defp normalize_fingerprint_part(nil), do: nil

  defp normalize_fingerprint_part(value) do
    case value |> to_string() |> String.trim() |> String.downcase() do
      "" -> nil
      norm -> norm
    end
  end

  @doc ~S[Changeset for inserting a user-confirmed relationship (`source: "user", status: "confirmed"`).]
  @spec user_relationship_changeset(map()) :: Ecto.Changeset.t()
  def user_relationship_changeset(attrs) when is_map(attrs) do
    %__MODULE__{}
    |> cast(attrs, [
      :source_document_id,
      :target_document_id,
      :user_id,
      :relationship_type,
      :rationale,
      :evidence
    ])
    |> put_change(:source, "user")
    |> put_change(:status, "confirmed")
    |> put_change(:confirmed_at, DateTime.utc_now(:second))
    |> validate_common_fields()
  end

  @doc ~S[Changeset for inserting a machine-suggested relationship (`source: "machine", status: "suggested"`).]
  @spec machine_relationship_changeset(map()) :: Ecto.Changeset.t()
  def machine_relationship_changeset(attrs) when is_map(attrs) do
    %__MODULE__{}
    |> cast(attrs, [
      :source_document_id,
      :target_document_id,
      :user_id,
      :relationship_type,
      :confidence,
      :rationale,
      :evidence,
      :evidence_fingerprint
    ])
    |> put_change(:source, "machine")
    |> put_change(:status, "suggested")
    |> put_change(:confirmed_at, nil)
    |> validate_common_fields()
  end

  @doc """
  Transitions a relationship to `:confirm` (`suggested -> confirmed`) or
  `:reject` (`suggested|confirmed -> rejected`). `rejected` is terminal.
  """
  @spec decide_relationship_changeset(t(), :confirm | :reject) :: Ecto.Changeset.t()
  def decide_relationship_changeset(%__MODULE__{} = rel, :confirm) do
    changeset = change(rel)

    if rel.status == "suggested" do
      changeset
      |> put_change(:status, "confirmed")
      |> put_change(:confirmed_at, DateTime.utc_now(:second))
      |> unique_constraint(:relationship_type, name: :document_relationships_active_unique_index)
      |> check_constraint(:status, name: :document_relationships_transition_check)
      |> check_constraint(:confirmed_at, name: :document_relationships_confirmed_at_check)
    else
      add_error(changeset, :status, "cannot confirm from #{rel.status}")
    end
  end

  def decide_relationship_changeset(%__MODULE__{} = rel, :reject) do
    changeset = change(rel)

    if rel.status in ["suggested", "confirmed"] do
      changeset
      |> put_change(:status, "rejected")
      |> put_change(:confirmed_at, nil)
      |> check_constraint(:status, name: :document_relationships_transition_check)
      |> check_constraint(:confirmed_at, name: :document_relationships_confirmed_at_check)
    else
      add_error(changeset, :status, "cannot reject from #{rel.status}")
    end
  end

  defp validate_common_fields(changeset) do
    changeset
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
    |> unique_constraint(:relationship_type, name: :document_relationships_active_unique_index)
    |> foreign_key_constraint(:source_document_id)
    |> foreign_key_constraint(:target_document_id)
    |> foreign_key_constraint(:user_id)
    |> check_constraint(:target_document_id, name: :document_relationships_no_self_link_check)
    |> check_constraint(:relationship_type, name: :document_relationships_type_check)
    |> check_constraint(:source, name: :document_relationships_source_check)
    |> check_constraint(:status, name: :document_relationships_status_check)
    |> check_constraint(:status, name: :document_relationships_initial_status_check)
    |> check_constraint(:confirmed_at, name: :document_relationships_confirmed_at_check)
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
