defmodule ZaimuTomo.Matters.MatterDocument do
  @moduledoc """
  Associates a user's `Document` with a `FinancialMatter` and records its role,
  provenance (`user` vs `system_suggestion`), and confirmation/rejection state.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias ZaimuTomo.Accounts.User
  alias ZaimuTomo.DocumentIntelligence.DocumentInterpretation
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Matters.FinancialMatter

  @link_sources ~w(user system_suggestion)
  @roles DocumentInterpretation.document_roles()

  @type t :: %__MODULE__{}

  schema "matter_documents" do
    field :role, :string
    field :link_source, :string
    field :confidence, :float
    field :rationale, :string
    field :confirmed_at, :utc_datetime
    field :rejected_at, :utc_datetime

    belongs_to :matter, FinancialMatter
    belongs_to :document, Document
    belongs_to :user, User

    timestamps(type: :utc_datetime)
  end

  @spec link_sources() :: [String.t()]
  def link_sources, do: @link_sources

  @doc "Derives the link's display state: `:confirmed`, `:rejected`, or `:suggested`."
  @spec state(t()) :: :confirmed | :rejected | :suggested
  def state(%__MODULE__{confirmed_at: %DateTime{}}), do: :confirmed
  def state(%__MODULE__{rejected_at: %DateTime{}}), do: :rejected
  def state(%__MODULE__{}), do: :suggested

  @doc false
  def changeset(matter_document, attrs) do
    matter_document
    |> cast(attrs, [
      :matter_id,
      :document_id,
      :user_id,
      :role,
      :link_source,
      :confidence,
      :rationale,
      :confirmed_at,
      :rejected_at
    ])
    |> validate_required([:matter_id, :document_id, :user_id, :role, :link_source])
    |> validate_inclusion(:role, @roles)
    |> validate_inclusion(:link_source, @link_sources)
    |> validate_length(:rationale, max: 1_000)
    |> validate_number(:confidence, greater_than_or_equal_to: 0.0, less_than_or_equal_to: 1.0)
    |> validate_confirmation_state()
    |> unique_constraint([:matter_id, :document_id])
    |> foreign_key_constraint(:matter_id)
    |> foreign_key_constraint(:document_id)
    |> foreign_key_constraint(:user_id)
    |> check_constraint(:confirmed_at, name: :matter_documents_confirmed_rejected_check)
    |> check_constraint(:role, name: :matter_documents_role_check)
    |> check_constraint(:link_source, name: :matter_documents_link_source_check)
  end

  defp validate_confirmation_state(changeset) do
    confirmed_at = get_field(changeset, :confirmed_at)
    rejected_at = get_field(changeset, :rejected_at)
    link_source = get_field(changeset, :link_source)

    cond do
      not is_nil(confirmed_at) and not is_nil(rejected_at) ->
        add_error(changeset, :confirmed_at, "cannot be set together with rejected_at")

      link_source == "user" and is_nil(confirmed_at) and is_nil(rejected_at) ->
        add_error(changeset, :confirmed_at, "is required for user-created links")

      true ->
        changeset
    end
  end
end
