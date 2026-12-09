defmodule ZaimuTomo.Matters.FinancialMatter do
  @moduledoc """
  A user-owned case file grouping related financial documents (for example,
  a multi-year tax sequence, an insurance claim, or a supplier dispute).

  Sole writer of `financial_matters.status` (`open`, `settled`, `archived`),
  backed by PostgreSQL `BEFORE INSERT` and `BEFORE UPDATE` triggers. Purely
  user-controlled: never mutates accounting, payment, or tax-claim records.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias ZaimuTomo.Accounts.User
  alias ZaimuTomo.Matters.MatterDocument

  @kinds ~w(tax insurance utility supplier other)
  @statuses ~w(open settled archived)

  @allowed_transitions %{
    "open" => ~w(open settled archived),
    "settled" => ~w(settled open archived),
    "archived" => ~w(archived open)
  }

  @kind_labels %{
    "tax" => "Tax",
    "insurance" => "Insurance",
    "utility" => "Utility",
    "supplier" => "Supplier",
    "other" => "Other"
  }

  @status_labels %{
    "open" => "Open",
    "settled" => "Settled",
    "archived" => "Archived"
  }

  @type t :: %__MODULE__{}

  schema "financial_matters" do
    field :kind, :string, default: "other"
    field :title, :string
    field :subject_label, :string
    field :issuer, :string
    field :status, :string, default: "open"

    belongs_to :user, User
    has_many :matter_documents, MatterDocument, foreign_key: :matter_id

    timestamps(type: :utc_datetime)
  end

  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @spec kind_label(String.t() | nil) :: String.t()
  def kind_label(kind), do: Map.get(@kind_labels, kind, "Other")

  @spec status_label(String.t() | nil) :: String.t()
  def status_label(status), do: Map.get(@status_labels, status, "Open")

  @spec kind_options() :: [{String.t(), String.t()}]
  def kind_options, do: Enum.map(@kinds, &{kind_label(&1), &1})

  @spec status_options() :: [{String.t(), String.t()}]
  def status_options, do: Enum.map(@statuses, &{status_label(&1), &1})

  @doc "Changeset for creating a new matter (always starts `open`)."
  @spec create_matter_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_matter_changeset(%__MODULE__{} = matter, attrs) when is_map(attrs) do
    matter
    |> cast(attrs, [:kind, :title, :subject_label, :issuer, :user_id])
    |> put_change(:status, "open")
    |> validate_matter_fields()
    |> check_constraint(:status, name: :financial_matters_initial_status_check)
  end

  @doc "Changeset for updating an existing matter and enforcing allowed status transitions."
  @spec update_matter_changeset(t(), map()) :: Ecto.Changeset.t()
  def update_matter_changeset(%__MODULE__{} = matter, attrs) when is_map(attrs) do
    matter
    |> cast(attrs, [:kind, :title, :subject_label, :issuer, :status])
    |> validate_matter_fields()
    |> validate_status_transition(matter.status)
    |> check_constraint(:status, name: :financial_matters_transition_check)
  end

  defp validate_matter_fields(changeset) do
    changeset
    |> update_change(:title, &trim_string/1)
    |> update_change(:subject_label, &trim_blank_to_nil/1)
    |> update_change(:issuer, &trim_blank_to_nil/1)
    |> validate_required([:user_id, :kind, :title, :status])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:status, @statuses)
    |> validate_length(:title, min: 1, max: 300)
    |> validate_length(:subject_label, max: 300)
    |> validate_length(:issuer, max: 300)
    |> foreign_key_constraint(:user_id)
    |> check_constraint(:kind, name: :financial_matters_kind_check)
    |> check_constraint(:status, name: :financial_matters_status_check)
  end

  defp validate_status_transition(changeset, current_status) do
    next_status = get_field(changeset, :status)
    allowed = Map.get(@allowed_transitions, current_status, [])

    if is_nil(current_status) or next_status in allowed do
      changeset
    else
      add_error(changeset, :status, "cannot transition from #{current_status} to #{next_status}")
    end
  end

  defp trim_string(value) when is_binary(value), do: String.trim(value)
  defp trim_string(value), do: value

  defp trim_blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_blank_to_nil(value), do: value
end
