defmodule ZaimuTomo.DocumentIntelligence.DocumentBrief do
  @moduledoc """
  Persisted current brief and provenance for a single document.

  At most one current brief row exists per `document_id`. When source text,
  effective interpretation, matter membership, or confirmed/rejected
  relationships change, the brief moves to `stale`; the UI never renders a
  stale brief as current.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias ZaimuTomo.Accounts.User
  alias ZaimuTomo.Documents.Document

  @statuses ~w(pending ready failed stale)

  @type t :: %__MODULE__{}

  schema "document_briefs" do
    field :status, :string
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

  @doc false
  def changeset(brief, attrs) do
    brief
    |> cast(attrs, [
      :document_id,
      :user_id,
      :status,
      :content,
      :retrieval_snapshot,
      :model_metadata,
      :error_details,
      :generated_at,
      :feedback_helpful,
      :feedback_recorded_at
    ])
    |> validate_required([:document_id, :user_id, :status, :retrieval_snapshot])
    |> validate_inclusion(:status, @statuses)
    |> validate_ready_content()
    |> unique_constraint(:document_id)
    |> foreign_key_constraint(:document_id)
    |> foreign_key_constraint(:user_id)
    |> check_constraint(:status, name: :document_briefs_status_check)
    |> check_constraint(:content, name: :document_briefs_ready_content_check)
  end

  @doc "Changeset for recording scoped user helpful/not-helpful feedback."
  def feedback_changeset(brief, helpful?) when is_boolean(helpful?) do
    change(brief,
      feedback_helpful: helpful?,
      feedback_recorded_at: DateTime.utc_now(:second)
    )
  end

  defp validate_ready_content(changeset) do
    if get_field(changeset, :status) == "ready" and is_nil(get_field(changeset, :content)) do
      add_error(changeset, :content, "is required when status is ready")
    else
      changeset
    end
  end
end
