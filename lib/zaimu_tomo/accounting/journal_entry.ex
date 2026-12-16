defmodule ZaimuTomo.Accounting.JournalEntry do
  use Ecto.Schema
  import Ecto.Changeset

  alias ZaimuTomo.Accounting.TaxDeductionClaim
  alias ZaimuTomo.Accounts.User
  alias ZaimuTomo.Currency
  alias ZaimuTomo.Fingerprint
  alias ZaimuTomo.Review.ReviewDecision

  @need_or_want_values ["need", "want"]
  # Compulsory charges that disposable income subtracts from gross income.
  @mandatory_kinds ["tax", "health_basic", "social"]
  @duplicate_invoice_index "journal_entries_user_issuer_number_unique_index"
  @duplicate_source_file_index "journal_entries_user_source_document_sha256_unique_index"

  @typedoc "Journal entry schema struct"
  @type t :: %__MODULE__{
          __meta__: Ecto.Schema.Metadata.t(),
          id: integer() | nil,
          amount_cents: integer() | nil,
          currency: String.t() | nil,
          date: Date.t() | nil,
          description: String.t() | nil,
          issuer: String.t() | nil,
          invoice_number: String.t() | nil,
          category: String.t() | nil,
          need_or_want: String.t() | nil,
          mandatory_kind: String.t() | nil,
          status: String.t() | nil,
          notes: String.t() | nil,
          source_document_sha256: String.t() | nil,
          source_file_reuse_confirmed: boolean(),
          review_decision_id: integer() | nil,
          user_id: integer() | nil,
          review_decision: Ecto.Schema.belongs_to(struct()),
          user: Ecto.Schema.belongs_to(struct()),
          tax_deduction_claim: Ecto.Schema.has_one(TaxDeductionClaim.t()),
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "journal_entries" do
    field :amount_cents, :integer
    field :currency, :string
    field :date, :date
    field :description, :string
    field :issuer, :string
    field :invoice_number, :string
    field :category, :string
    field :need_or_want, :string
    field :mandatory_kind, :string
    field :status, :string
    field :notes, :string
    # Posting-time snapshot of the source document's fingerprint. A database
    # trigger refuses any change once it is set.
    field :source_document_sha256, :string, redact: true
    field :source_file_reuse_confirmed, :boolean, default: false

    belongs_to :review_decision, ReviewDecision
    belongs_to :user, User
    has_one :tax_deduction_claim, TaxDeductionClaim

    timestamps(type: :utc_datetime)
  end

  @doc """
  An entry starts uncategorized, and `changeset_for_categorize/2` posts it.
  Database triggers refuse any other start or move, whoever writes it.
  """
  @spec changeset_for_create(map()) :: Ecto.Changeset.t(t())
  def changeset_for_create(attrs) do
    %__MODULE__{}
    |> cast(attrs, [
      :review_decision_id,
      :user_id,
      :amount_cents,
      :currency,
      :date,
      :description,
      :issuer,
      :invoice_number,
      :source_document_sha256,
      :source_file_reuse_confirmed
    ])
    |> Currency.normalize_and_validate(:currency)
    |> validate_required([:review_decision_id, :user_id, :amount_cents, :currency, :date])
    |> put_change(:status, "uncategorized")
    |> foreign_key_constraint(:review_decision_id)
    |> foreign_key_constraint(:user_id)
    |> unique_constraint(:review_decision_id)
    |> fingerprint_constraints()
    |> unique_constraint(:invoice_number,
      name: @duplicate_invoice_index,
      message: "has already been recorded for this issuer"
    )
  end

  defp fingerprint_constraints(changeset) do
    changeset
    |> validate_format(:source_document_sha256, Fingerprint.format())
    |> unique_constraint(:source_document_sha256,
      name: @duplicate_source_file_index,
      message: "the same file has already been recorded"
    )
  end

  @doc "Name of the unique (user, issuer, invoice number) index."
  @spec duplicate_invoice_index() :: String.t()
  def duplicate_invoice_index, do: @duplicate_invoice_index

  @doc "Name of the unique (user, source file digest) index over unconfirmed postings."
  @spec duplicate_source_file_index() :: String.t()
  def duplicate_source_file_index, do: @duplicate_source_file_index

  @doc """
  Books an entry with its category and need/want choice, and optionally the
  compulsory charge it is (`mandatory_kind`: a tax, basic health insurance, or
  social contributions). Booking is what posts an entry, so the status is set
  here and is not an input.
  """
  @spec changeset_for_categorize(t(), map()) :: Ecto.Changeset.t(t())
  def changeset_for_categorize(%__MODULE__{} = entry, attrs) do
    entry
    |> cast(attrs, [:category, :need_or_want, :mandatory_kind, :notes])
    |> validate_required([:category, :need_or_want])
    |> validate_inclusion(:need_or_want, @need_or_want_values)
    |> validate_inclusion(:mandatory_kind, @mandatory_kinds)
    |> put_change(:status, "posted")
    |> check_constraint(:need_or_want, name: :journal_entries_need_or_want_check)
    |> check_constraint(:mandatory_kind, name: :journal_entries_mandatory_kind_check)
    |> check_constraint(:mandatory_kind,
      name: :journal_entries_mandatory_kind_immutable_check,
      message: "cannot change once posted"
    )
  end

  @spec need_or_want_values() :: [String.t()]
  def need_or_want_values, do: @need_or_want_values

  @doc "Select options for the mandatory charge an entry can be booked as."
  @spec mandatory_kind_options() :: [{String.t(), String.t()}]
  def mandatory_kind_options do
    Enum.map(@mandatory_kinds, &{mandatory_kind_label(&1), &1})
  end

  @spec mandatory_kind_label(String.t() | nil) :: String.t()
  def mandatory_kind_label("tax"), do: "Taxes"
  def mandatory_kind_label("health_basic"), do: "Basic health insurance (LAMal)"
  def mandatory_kind_label("social"), do: "Social contributions"
  def mandatory_kind_label(nil), do: "None"
end
