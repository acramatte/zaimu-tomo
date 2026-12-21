defmodule ZaimuTomo.Budgets.CategoryBudget do
  @moduledoc """
  An optional spending ceiling for a free-text journal category, evaluated
  either per calendar month (`"monthly"`) or year to date (`"annual"`).

  Amounts are stored in cents (`limit_cents`) and edited in major units via
  the virtual decimal `:limit` field, matching `IncomeRecord`. Matching against
  posted journal entries uses `normalize_category/1` (`lower(btrim(category))`).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @periods ["monthly", "annual"]
  # The limit_cents column is Postgres `integer`.
  @max_cents 2_147_483_647

  @type t :: %__MODULE__{
          __meta__: Ecto.Schema.Metadata.t(),
          id: integer() | nil,
          category: String.t() | nil,
          period: String.t(),
          limit_cents: integer() | nil,
          limit: Decimal.t() | nil,
          user_id: integer() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "category_budgets" do
    field :category, :string
    field :period, :string, default: "monthly"
    field :limit_cents, :integer
    field :limit, :decimal, virtual: true

    belongs_to :user, ZaimuTomo.Accounts.User

    timestamps(type: :utc_datetime)
  end

  @doc """
  Casts and validates a category ceiling. For a loaded record, `:limit` is
  seeded from `:limit_cents` so changing only `:period` keeps the amount,
  while clearing `:limit` fails required validation.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t(t())
  def changeset(%__MODULE__{} = budget, attrs) do
    budget
    |> stored_limit()
    |> cast(attrs, [:category, :period, :limit])
    |> update_change(:category, &(&1 && String.trim(&1)))
    |> validate_required([:category, :period, :limit])
    |> validate_length(:category, max: 255)
    |> validate_inclusion(:period, @periods)
    |> validate_number(:limit, greater_than: 0)
    |> put_limit_cents()
    |> unique_constraint(:category,
      name: :category_budgets_user_category_index,
      message: "already has a budget ceiling"
    )
    |> check_constraint(:category, name: :category_budgets_category_not_blank_check)
    |> check_constraint(:period, name: :category_budgets_period_check)
    |> check_constraint(:limit, name: :category_budgets_limit_cents_check)
  end

  @doc "Canonical key used to match category ceilings against journal entries."
  @spec normalize_category(String.t()) :: String.t()
  def normalize_category(category) when is_binary(category) do
    category |> String.trim() |> String.downcase()
  end

  @spec periods() :: [String.t()]
  def periods, do: @periods

  @spec period_options() :: [{String.t(), String.t()}]
  def period_options, do: [{"Monthly", "monthly"}, {"Annual (year to date)", "annual"}]

  @spec period_label(String.t()) :: String.t()
  def period_label("monthly"), do: "Monthly"
  def period_label("annual"), do: "Annual"

  defp stored_limit(%__MODULE__{__meta__: %{state: :loaded}, limit_cents: cents} = budget)
       when is_integer(cents) do
    %{budget | limit: cents |> Decimal.div(100) |> Decimal.round(2)}
  end

  defp stored_limit(budget), do: budget

  defp put_limit_cents(changeset) do
    case fetch_change(changeset, :limit) do
      {:ok, %Decimal{} = amount} -> convert_limit_to_cents(changeset, amount)
      _ -> changeset
    end
  end

  defp convert_limit_to_cents(changeset, amount) do
    cents = Decimal.mult(amount, 100)

    cond do
      not Decimal.equal?(cents, Decimal.round(cents, 0)) ->
        add_error(changeset, :limit, "must have at most two decimal places")

      Decimal.gt?(cents, @max_cents) ->
        add_error(changeset, :limit, "is too large")

      Decimal.gt?(cents, 0) ->
        put_change(changeset, :limit_cents, Decimal.to_integer(cents))

      true ->
        changeset
    end
  end
end
