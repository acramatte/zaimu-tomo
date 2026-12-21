defmodule ZaimuTomo.Budgets.SpendingPlan do
  @moduledoc """
  A user's optional disposable-income targets: the percentage of disposable
  income to save (`savings_target_pct`) and the maximum share of disposable
  income allowed for wants (`wants_limit_pct`).
  """
  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{
          __meta__: Ecto.Schema.Metadata.t(),
          id: integer() | nil,
          savings_target_pct: integer() | nil,
          wants_limit_pct: integer() | nil,
          user_id: integer() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "spending_plans" do
    field :savings_target_pct, :integer
    field :wants_limit_pct, :integer

    belongs_to :user, ZaimuTomo.Accounts.User

    timestamps(type: :utc_datetime)
  end

  @doc """
  Casts and validates optional savings-rate and wants-limit percentages.
  When both are set, their sum cannot exceed 100%.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t(t())
  def changeset(%__MODULE__{} = plan, attrs) do
    plan
    |> cast(attrs, [:savings_target_pct, :wants_limit_pct])
    |> validate_number(:savings_target_pct,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 100
    )
    |> validate_number(:wants_limit_pct,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 100
    )
    |> validate_pct_sum()
    |> unique_constraint(:user_id)
    |> check_constraint(:savings_target_pct, name: :spending_plans_savings_target_pct_check)
    |> check_constraint(:wants_limit_pct, name: :spending_plans_wants_limit_pct_check)
    |> check_constraint(:wants_limit_pct,
      name: :spending_plans_pct_sum_check,
      message: "plus savings target cannot exceed 100%"
    )
  end

  @doc "True when at least one disposable-income target percentage is configured."
  @spec configured?(t()) :: boolean()
  def configured?(%__MODULE__{savings_target_pct: savings, wants_limit_pct: wants}),
    do: not is_nil(savings) or not is_nil(wants)

  defp validate_pct_sum(%{valid?: false} = changeset), do: changeset

  defp validate_pct_sum(changeset) do
    savings = get_field(changeset, :savings_target_pct)
    wants = get_field(changeset, :wants_limit_pct)

    if is_integer(savings) and is_integer(wants) and savings + wants > 100 do
      add_error(changeset, :wants_limit_pct, "plus savings target cannot exceed 100%")
    else
      changeset
    end
  end
end
