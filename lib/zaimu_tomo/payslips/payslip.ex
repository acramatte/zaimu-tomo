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
  `month` as `YYYY-MM` or a date) and clears an earlier failure. Only
  `ExtractJob` calls this.
  """
  @spec read_changeset(t(), map()) :: Ecto.Changeset.t(t())
  def read_changeset(%__MODULE__{} = payslip, object) do
    payslip
    |> cast(month_attrs(object), @read_fields)
    |> update_change(:employer, &String.trim/1)
    |> Currency.normalize_and_validate(:currency)
    |> validate_required(@read_fields)
    |> validate_length(:employer, max: 255)
    |> validate_number(:gross_cents, greater_than_or_equal_to: 0)
    |> validate_number(:social_contributions_cents, greater_than_or_equal_to: 0)
    |> validate_number(:withholding_tax_cents, greater_than_or_equal_to: 0)
    |> update_change(:month, &Date.beginning_of_month/1)
    |> put_change(:extracted_at, DateTime.utc_now(:second))
    |> put_change(:failure_code, nil)
  end

  defp month_attrs(%{"month" => <<_::binary-size(4), ?-, _::binary-size(2)>> = month} = attrs),
    do: %{attrs | "month" => month <> "-01"}

  defp month_attrs(attrs), do: attrs
end
