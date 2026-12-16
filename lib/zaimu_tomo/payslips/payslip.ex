defmodule ZaimuTomo.Payslips.Payslip do
  @moduledoc """
  An uploaded payslip and the figures read from it.

  The upload fields come from `upload_changeset/2`. The read figures,
  `extracted_at`, and `failure_code` are written only by
  `ZaimuTomo.Payslips.ExtractJob`, through `read_changeset/2`. The status is
  derived, never stored: see `ZaimuTomo.Payslips.status/2`. The figures count
  toward disposable income only once the user confirms them as an income
  record (`income_record`).
  """
  use Ecto.Schema
  import Ecto.Changeset

  alias ZaimuTomo.Currency
  alias ZaimuTomo.Fingerprint
  alias ZaimuTomo.Income.IncomeRecord

  @read_fields [
    :employer,
    :month,
    :currency,
    :gross_cents,
    :social_contributions_cents,
    :withholding_tax_cents,
    :net_paid_cents
  ]

  @type t :: %__MODULE__{}

  schema "payslips" do
    field :filename, :string
    field :object_key, :string
    field :content_sha256, :string, redact: true
    field :extracted_at, :utc_datetime
    field :employer, :string
    field :month, :date
    field :currency, :string
    field :gross_cents, :integer
    field :social_contributions_cents, :integer
    field :withholding_tax_cents, :integer
    field :net_paid_cents, :integer
    field :failure_code, :string
    field :user_id, :id

    has_one :income_record, IncomeRecord

    timestamps(type: :utc_datetime)
  end

  @doc false
  def upload_changeset(payslip, attrs) do
    payslip
    |> cast(attrs, [:filename, :object_key, :content_sha256])
    |> validate_required([:filename, :object_key, :content_sha256])
    |> validate_length(:filename, max: 255)
    |> validate_length(:object_key, max: 255)
    |> validate_format(:content_sha256, Fingerprint.format())
    |> unique_constraint(:object_key)
    |> unique_constraint(:content_sha256, name: :payslips_user_id_content_sha256_index)
  end

  @doc """
  Records the figures the extractor read (string keys, amounts in cents,
  `month` as `YYYY-MM` or a date), replacing every figure of an earlier read,
  and clears an earlier failure. Only `ExtractJob` calls this.
  """
  @spec read_changeset(t(), map()) :: Ecto.Changeset.t(t())
  def read_changeset(%__MODULE__{} = payslip, object) do
    # Cast onto blank figures, so a field this read lacks fails validation
    # instead of keeping the earlier read's value.
    payslip
    |> struct(Map.new(@read_fields, &{&1, nil}))
    |> cast(month_attrs(object), @read_fields)
    |> update_change(:employer, &String.trim/1)
    |> Currency.normalize_and_validate(:currency)
    |> validate_required(@read_fields)
    |> validate_length(:employer, max: 255)
    |> validate_amounts()
    |> update_change(:month, &Date.beginning_of_month/1)
    |> put_change(:extracted_at, DateTime.utc_now(:second))
    |> put_change(:failure_code, nil)
  end

  # The cents columns are Postgres `integer`. Net pay may be negative, as
  # when an advance is paid back.
  @max_cents 2_147_483_647

  defp validate_amounts(changeset) do
    [:gross_cents, :social_contributions_cents, :withholding_tax_cents]
    |> Enum.reduce(changeset, fn field, changeset ->
      validate_number(changeset, field,
        greater_than_or_equal_to: 0,
        less_than_or_equal_to: @max_cents
      )
    end)
    |> validate_number(:net_paid_cents,
      greater_than_or_equal_to: -@max_cents,
      less_than_or_equal_to: @max_cents
    )
  end

  @doc "What was read and when, to tell whether a payslip was read again since it was loaded."
  @spec reading(t()) :: map()
  def reading(%__MODULE__{} = payslip), do: Map.take(payslip, [:extracted_at | @read_fields])

  defp month_attrs(%{"month" => <<_::binary-size(4), ?-, _::binary-size(2)>> = month} = attrs),
    do: %{attrs | "month" => month <> "-01"}

  defp month_attrs(attrs), do: attrs
end
