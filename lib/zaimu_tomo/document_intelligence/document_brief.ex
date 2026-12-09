defmodule ZaimuTomo.DocumentIntelligence.DocumentBrief do
  @moduledoc """
  Persisted current brief and provenance for a single document.

  Sole writer of `document_briefs.status` (`pending`, `ready`, `failed`,
  `stale`), backed by PostgreSQL `BEFORE INSERT` and `BEFORE UPDATE` triggers.

  At most one current brief row exists per `document_id`. Every generation pass
  enters `pending` and bumps `generation`; if source text, effective
  interpretation, matter membership, or confirmed/rejected relationships change
  mid-run, the brief moves to `stale` so an outdated in-flight run cannot
  overwrite it with pre-edit output.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias ZaimuTomo.Accounts.User
  alias ZaimuTomo.Documents.Document

  @statuses ~w(pending ready failed stale)

  @type t :: %__MODULE__{}

  schema "document_briefs" do
    field :status, :string
    field :generation, :integer, default: 1
    field :content, :map
    field :retrieval_snapshot, :map, default: %{}
    field :model_metadata, :map
    field :error_details, :map
    field :generated_at, :utc_datetime
    field :feedback_helpful, :boolean
    field :feedback_recorded_at, :utc_datetime

    belongs_to :document, Document
    belongs_to :user, User

    timestamps(type: :utc_datetime)
  end

  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc """
  Inserts a new `pending` brief (`generation = 1`) or transitions an existing
  brief into `pending` while incrementing `generation`.
  """
  @spec pending_brief_changeset(t(), map()) :: Ecto.Changeset.t()
  def pending_brief_changeset(%__MODULE__{id: nil} = brief, attrs) when is_map(attrs) do
    brief
    |> cast(attrs, [:document_id, :user_id, :retrieval_snapshot])
    |> put_change(:status, "pending")
    |> put_change(:generation, 1)
    |> put_change(:error_details, nil)
    |> validate_common_fields()
    |> check_constraint(:status, name: :document_briefs_initial_status_check)
  end

  def pending_brief_changeset(%__MODULE__{} = brief, attrs) when is_map(attrs) do
    next_gen = (brief.generation || 1) + 1

    brief
    |> cast(attrs, [:retrieval_snapshot])
    |> put_change(:status, "pending")
    |> put_change(:generation, next_gen)
    |> put_change(:error_details, nil)
    |> validate_common_fields()
    |> check_constraint(:status, name: :document_briefs_transition_check)
  end

  @doc """
  Completes a `pending` brief as `:ready` (with validated cited `content`) or
  `:failed` (with durable `error_details`). Rejects completion from non-pending
  states (such as `stale`).
  """
  @spec complete_brief_changeset(t(), :ready | :failed, map()) :: Ecto.Changeset.t()
  def complete_brief_changeset(%__MODULE__{} = brief, :ready, attrs) when is_map(attrs) do
    if brief.status == "pending" do
      brief
      |> cast(attrs, [:content, :retrieval_snapshot, :model_metadata, :generated_at])
      |> put_change(:status, "ready")
      |> put_change(:error_details, nil)
      |> put_change(:feedback_helpful, nil)
      |> put_change(:feedback_recorded_at, nil)
      |> validate_common_fields()
      |> check_constraint(:status, name: :document_briefs_transition_check)
    else
      brief
      |> change()
      |> add_error(:status, "cannot complete as ready from #{brief.status}")
    end
  end

  def complete_brief_changeset(%__MODULE__{} = brief, :failed, attrs) when is_map(attrs) do
    if brief.status == "pending" do
      brief
      |> cast(attrs, [:retrieval_snapshot, :model_metadata, :error_details])
      |> put_change(:status, "failed")
      |> put_change(:content, nil)
      |> put_change(:generated_at, nil)
      |> validate_required([:error_details])
      |> validate_common_fields()
      |> check_constraint(:status, name: :document_briefs_transition_check)
    else
      brief
      |> change()
      |> add_error(:status, "cannot complete as failed from #{brief.status}")
    end
  end

  @doc "Transitions a `pending`, `ready`, or `failed` brief to `stale`."
  @spec stale_brief_changeset(t()) :: Ecto.Changeset.t()
  def stale_brief_changeset(%__MODULE__{} = brief) do
    if brief.status in ["pending", "ready", "failed"] do
      brief
      |> change(status: "stale")
      |> check_constraint(:status, name: :document_briefs_transition_check)
    else
      brief
      |> change()
      |> add_error(:status, "cannot mark stale from #{brief.status}")
    end
  end

  @doc "Changeset for recording scoped user helpful/not-helpful feedback."
  @spec feedback_changeset(t(), boolean()) :: Ecto.Changeset.t()
  def feedback_changeset(%__MODULE__{} = brief, helpful?) when is_boolean(helpful?) do
    change(brief,
      feedback_helpful: helpful?,
      feedback_recorded_at: DateTime.utc_now(:second)
    )
  end

  defp validate_common_fields(changeset) do
    changeset
    |> validate_required([:document_id, :user_id, :status, :generation, :retrieval_snapshot])
    |> validate_inclusion(:status, @statuses)
    |> validate_number(:generation, greater_than_or_equal_to: 1)
    |> validate_ready_content()
    |> unique_constraint(:document_id)
    |> foreign_key_constraint(:document_id)
    |> foreign_key_constraint(:user_id)
    |> check_constraint(:status, name: :document_briefs_status_check)
    |> check_constraint(:generation, name: :document_briefs_generation_check)
    |> check_constraint(:content, name: :document_briefs_ready_content_check)
  end

  defp validate_ready_content(changeset) do
    if get_field(changeset, :status) == "ready" and is_nil(get_field(changeset, :content)) do
      add_error(changeset, :content, "is required when status is ready")
    else
      changeset
    end
  end
end
