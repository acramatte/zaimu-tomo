defmodule ZaimuTomo.DocumentIntelligence.DocumentInterpretation do
  @moduledoc """
  Versioned structured interpretation of a single document.

  Machine-generated readings (`source: "machine"`) and user corrections
  (`source: "user"`) are stored as separate rows so user judgment supersedes
  automation without overwriting machine provenance.

  Sole writer of `document_interpretations.status` (`ready`, `failed`,
  `superseded`), backed by PostgreSQL `BEFORE INSERT` and `BEFORE UPDATE`
  triggers.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias ZaimuTomo.Accounts.User
  alias ZaimuTomo.Currency
  alias ZaimuTomo.DocumentEvidence.DocumentText
  alias ZaimuTomo.Documents.Document

  @sources ~w(machine user)
  @statuses ~w(ready failed superseded)
  @document_roles ~w(
    tax_assessment
    provisional_tax_bill
    reconciliation
    reminder
    credit_note
    payment_confirmation
    invoice
    correspondence
    other
  )

  @role_labels %{
    "tax_assessment" => "Tax assessment",
    "provisional_tax_bill" => "Provisional tax bill",
    "reconciliation" => "Reconciliation",
    "reminder" => "Reminder",
    "credit_note" => "Credit note",
    "payment_confirmation" => "Payment confirmation",
    "invoice" => "Invoice",
    "correspondence" => "Correspondence",
    "other" => "Other"
  }

  defmodule ReferenceNumber do
    @moduledoc "Embedded normalized document identifier (invoice #, assessment #, QR ref, etc.)."
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field :kind, :string
      field :value, :string
      field :normalized, :string
    end

    def changeset(ref, attrs) do
      ref
      |> cast(attrs, [:kind, :value, :normalized])
      |> validate_required([:kind, :value])
      |> validate_length(:kind, max: 100)
      |> validate_length(:value, max: 200)
      |> put_normalized()
      |> validate_required([:normalized])
    end

    defp put_normalized(changeset) do
      value = get_field(changeset, :value)
      normalized = get_field(changeset, :normalized)

      cond do
        is_binary(normalized) and String.trim(normalized) != "" ->
          put_change(changeset, :normalized, normalize(normalized))

        is_binary(value) ->
          case normalize(value) do
            "" -> changeset
            norm -> put_change(changeset, :normalized, norm)
          end

        true ->
          changeset
      end
    end

    @doc "Normalizes an identifier for deterministic exact matching."
    @spec normalize(String.t()) :: String.t()
    def normalize(value) when is_binary(value) do
      value
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]/u, "")
    end
  end

  defmodule Period do
    @moduledoc "Embedded tax or service period referenced by a document."
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field :kind, :string
      field :start_date, :date
      field :end_date, :date
      field :label, :string
    end

    def changeset(period, attrs) do
      period
      |> cast(attrs, [:kind, :start_date, :end_date, :label])
      |> validate_required([:kind, :label])
      |> validate_length(:kind, max: 100)
      |> validate_length(:label, max: 200)
      |> validate_date_order()
    end

    defp validate_date_order(changeset) do
      start_date = get_field(changeset, :start_date)
      end_date = get_field(changeset, :end_date)

      if start_date && end_date && Date.compare(end_date, start_date) == :lt do
        add_error(changeset, :end_date, "cannot be earlier than start_date")
      else
        changeset
      end
    end
  end

  defmodule Obligation do
    @moduledoc "Embedded payment obligation stated in a document."
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field :amount_cents, :integer
      field :currency, :string
      field :due_date, :date
      field :reference, :string
    end

    def changeset(obligation, attrs) do
      obligation
      |> cast(attrs, [:amount_cents, :currency, :due_date, :reference])
      |> Currency.normalize_and_validate(:currency)
      |> validate_length(:reference, max: 200)
      |> validate_non_empty()
    end

    defp validate_non_empty(changeset) do
      has_amount? = is_integer(get_field(changeset, :amount_cents))
      has_currency? = is_binary(get_field(changeset, :currency))
      has_ref? = is_binary(get_field(changeset, :reference))

      cond do
        has_amount? and not has_currency? ->
          add_error(changeset, :currency, "is required when amount_cents is set")

        not has_amount? and not has_ref? ->
          add_error(changeset, :amount_cents, "or reference must be present")

        true ->
          changeset
      end
    end
  end

  @type t :: %__MODULE__{}

  schema "document_interpretations" do
    field :source, :string
    field :status, :string
    field :document_role, :string
    field :document_date, :date
    field :issuer, :string
    field :subject_label, :string
    field :confidence, :float
    field :error_details, :map
    field :model_metadata, :map

    embeds_many :reference_numbers, ReferenceNumber, on_replace: :delete
    embeds_many :periods, Period, on_replace: :delete
    embeds_many :obligations, Obligation, on_replace: :delete

    belongs_to :document, Document
    belongs_to :document_text, DocumentText
    belongs_to :user, User

    timestamps(type: :utc_datetime)
  end

  @doc "Allowed document role values from the specification vocabulary."
  @spec document_roles() :: [String.t()]
  def document_roles, do: @document_roles

  @doc "Allowed status values (`ready`, `failed`, `superseded`)."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc "Human-readable label for a document role."
  @spec role_label(String.t() | nil) :: String.t()
  def role_label(role), do: Map.get(@role_labels, role, "Unclassified")

  @doc "Select options `{label, value}` for document role forms."
  @spec role_options() :: [{String.t(), String.t()}]
  def role_options do
    Enum.map(@document_roles, &{role_label(&1), &1})
  end

  @doc "Normalizes a reference string for exact identifier matching."
  @spec normalize_reference(String.t()) :: String.t()
  def normalize_reference(value), do: ReferenceNumber.normalize(value)

  @doc ~S(Changeset for inserting a validated `source: "machine", status: "ready"` row.)
  @spec machine_ready_changeset(map()) :: Ecto.Changeset.t()
  def machine_ready_changeset(attrs) when is_map(attrs) do
    %__MODULE__{}
    |> cast(attrs, [
      :document_id,
      :document_text_id,
      :user_id,
      :document_role,
      :document_date,
      :issuer,
      :subject_label,
      :confidence,
      :model_metadata
    ])
    |> put_change(:source, "machine")
    |> put_change(:status, "ready")
    |> cast_structured_embeds()
    |> validate_required([:document_id, :document_text_id, :user_id, :document_role])
    |> validate_common_fields()
  end

  @doc ~S(Changeset for inserting a durable `source: "machine", status: "failed"` row.)
  @spec machine_failed_changeset(map()) :: Ecto.Changeset.t()
  def machine_failed_changeset(attrs) when is_map(attrs) do
    %__MODULE__{}
    |> cast(attrs, [
      :document_id,
      :document_text_id,
      :user_id,
      :error_details,
      :model_metadata
    ])
    |> put_change(:source, "machine")
    |> put_change(:status, "failed")
    |> validate_required([:document_id, :document_text_id, :user_id, :error_details])
    |> validate_common_fields()
  end

  @doc ~S(Changeset for inserting a `source: "user", status: "ready"` override row.)
  @spec user_ready_changeset(map()) :: Ecto.Changeset.t()
  def user_ready_changeset(attrs) when is_map(attrs) do
    %__MODULE__{}
    |> cast(attrs, [
      :document_id,
      :user_id,
      :document_role,
      :document_date,
      :issuer,
      :subject_label
    ])
    |> put_change(:source, "user")
    |> put_change(:status, "ready")
    |> cast_structured_embeds()
    |> validate_required([:document_id, :user_id])
    |> validate_common_fields()
  end

  @doc "Transitions an active (`ready` or `failed`) interpretation to `superseded`."
  @spec supersede_interpretation_changeset(t()) :: Ecto.Changeset.t()
  def supersede_interpretation_changeset(%__MODULE__{} = interpretation) do
    changeset = change(interpretation)

    if interpretation.status in ["ready", "failed"] do
      changeset
      |> put_change(:status, "superseded")
      |> check_constraint(:status, name: :document_interpretations_transition_check)
    else
      add_error(changeset, :status, "cannot supersede from #{interpretation.status}")
    end
  end

  @doc "Validates a machine-produced structured interpretation payload before persistence."
  @spec payload_changeset(map()) :: Ecto.Changeset.t()
  def payload_changeset(attrs) when is_map(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:document_role, :document_date, :issuer, :subject_label, :confidence])
    |> cast_structured_embeds()
    |> validate_required([:document_role])
    |> validate_inclusion(:document_role, @document_roles)
    |> validate_number(:confidence, greater_than_or_equal_to: 0.0, less_than_or_equal_to: 1.0)
    |> validate_length(:issuer, max: 300)
    |> validate_length(:subject_label, max: 300)
  end

  defp cast_structured_embeds(changeset) do
    changeset
    |> cast_embed(:reference_numbers, with: &ReferenceNumber.changeset/2)
    |> cast_embed(:periods, with: &Period.changeset/2)
    |> cast_embed(:obligations, with: &Obligation.changeset/2)
  end

  defp validate_common_fields(changeset) do
    changeset
    |> update_change(:issuer, &trim_blank_to_nil/1)
    |> update_change(:subject_label, &trim_blank_to_nil/1)
    |> validate_inclusion(:source, @sources)
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:document_role, @document_roles)
    |> validate_number(:confidence, greater_than_or_equal_to: 0.0, less_than_or_equal_to: 1.0)
    |> validate_length(:issuer, max: 300)
    |> validate_length(:subject_label, max: 300)
    |> unique_constraint([:document_id, :source],
      name: :document_interpretations_active_unique_index
    )
    |> foreign_key_constraint(:document_id)
    |> foreign_key_constraint(:document_text_id)
    |> foreign_key_constraint(:user_id)
    |> check_constraint(:source, name: :document_interpretations_source_check)
    |> check_constraint(:status, name: :document_interpretations_status_check)
    |> check_constraint(:status, name: :document_interpretations_initial_status_check)
    |> check_constraint(:document_role, name: :document_interpretations_role_check)
    |> check_constraint(:confidence, name: :document_interpretations_confidence_check)
  end

  defp trim_blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_blank_to_nil(value), do: value
end
