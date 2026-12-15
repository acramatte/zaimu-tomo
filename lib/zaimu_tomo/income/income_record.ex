defmodule ZaimuTomo.Income.IncomeRecord do
  @moduledoc """
  One month's pay from one source, as printed on the payslip: gross pay, the
  social contributions withheld (AVS/AI/APG, AC, LPP, AANP, as one total), and
  tax withheld at source. Amounts are stored in cents; the form edits them in
  major units through the virtual decimal fields.
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias ZaimuTomo.Currency

  @amount_fields [
    gross: :gross_cents,
    social_contributions: :social_contributions_cents,
    withholding_tax: :withholding_tax_cents
  ]

  @type t :: %__MODULE__{}

  schema "income_records" do
    field :month, :date
    field :source, :string
    field :currency, :string
    field :gross_cents, :integer
    field :social_contributions_cents, :integer, default: 0
    field :withholding_tax_cents, :integer, default: 0

    field :gross, :decimal, virtual: true
    field :social_contributions, :decimal, virtual: true
    field :withholding_tax, :decimal, virtual: true

    belongs_to :user, ZaimuTomo.Accounts.User
    # Set by `Income.create_income_record/3` when the month is confirmed from
    # an uploaded payslip; nil for a month typed by hand.
    belongs_to :payslip, ZaimuTomo.Payslips.Payslip

    timestamps(type: :utc_datetime)
  end

  # The cents columns are Postgres `integer`.
  @max_cents 2_147_483_647

  @doc """
  Casts the form fields. `month` takes a date or a `YYYY-MM` string and is
  stored as the first day of the month; amounts are non-negative with at most
  two decimals, and the deductions cannot exceed the gross pay.

  A stored record's amounts are compared against its stored cents, so
  clearing a deduction on edit sets it to zero.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t(t())
  def changeset(%__MODULE__{} = record, attrs) do
    record
    |> stored_amounts()
    |> cast(month_attrs(attrs), [:month, :source, :currency | Keyword.keys(@amount_fields)])
    |> update_change(:source, &(&1 && String.trim(&1)))
    |> Currency.normalize_and_validate(:currency)
    |> validate_required([:month, :source, :currency, :gross])
    |> validate_length(:source, max: 255)
    |> update_change(:month, &Date.beginning_of_month/1)
    |> put_amounts()
    |> validate_deductions()
    |> unique_constraint(:source,
      name: :income_records_user_month_source_index,
      message: "already has income recorded for this month"
    )
    |> check_constraint(:gross, name: :income_records_amounts_check)
    |> unique_constraint(:payslip_id, message: "is already confirmed as income")
  end

  # Fills the virtual amount fields of a stored record from its cents, so the
  # edit form shows them and a cleared field casts as a change.
  defp stored_amounts(%__MODULE__{__meta__: %{state: :loaded}} = record) do
    Enum.reduce(@amount_fields, record, fn {field, cents_field}, record ->
      amount = record |> Map.fetch!(cents_field) |> Decimal.div(100) |> Decimal.round(2)
      Map.put(record, field, amount)
    end)
  end

  defp stored_amounts(record), do: record

  @doc "Gross pay minus social contributions and tax withheld at source."
  @spec net_cents(t()) :: integer()
  def net_cents(%__MODULE__{} = record) do
    record.gross_cents - record.social_contributions_cents - record.withholding_tax_cents
  end

  # `<input type="month">` submits `YYYY-MM`.
  defp month_attrs(%{"month" => <<_::binary-size(4), ?-, _::binary-size(2)>> = month} = attrs),
    do: %{attrs | "month" => month <> "-01"}

  defp month_attrs(attrs), do: attrs

  defp put_amounts(changeset) do
    Enum.reduce(@amount_fields, changeset, fn {field, cents_field}, changeset ->
      changeset = validate_number(changeset, field, greater_than_or_equal_to: 0)

      case fetch_change(changeset, field) do
        {:ok, amount} -> put_cents(changeset, field, cents_field, amount)
        :error -> changeset
      end
    end)
  end

  defp put_cents(changeset, _field, cents_field, nil), do: put_change(changeset, cents_field, 0)

  defp put_cents(changeset, field, cents_field, amount) do
    cents = Decimal.mult(amount, 100)

    cond do
      not Decimal.equal?(cents, Decimal.round(cents, 0)) ->
        add_error(changeset, field, "must have at most two decimal places")

      Decimal.gt?(cents, @max_cents) ->
        add_error(changeset, field, "is too large")

      true ->
        put_change(changeset, cents_field, Decimal.to_integer(cents))
    end
  end

  defp validate_deductions(%{valid?: false} = changeset), do: changeset

  defp validate_deductions(changeset) do
    gross = get_field(changeset, :gross_cents)

    deductions =
      get_field(changeset, :social_contributions_cents) +
        get_field(changeset, :withholding_tax_cents)

    if deductions > gross do
      add_error(changeset, :gross, "must be at least the contributions and tax withheld")
    else
      changeset
    end
  end
end
