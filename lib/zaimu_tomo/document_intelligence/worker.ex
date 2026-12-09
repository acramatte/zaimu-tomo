defmodule ZaimuTomo.DocumentIntelligence.Worker do
  @moduledoc """
  Fail-open Oban worker on the bounded `:intelligence` queue that runs
  structured document interpretation, conservative relationship & matter
  suggestion refresh, and cited brief generation for one document.

  Uniqueness covers queued/retryable states (`[:available, :scheduled, :retryable]`,
  deliberately excluding `:executing`) so an edit made while a brief is
  generating queues one fresh follow-up run instead of being silently dropped.
  Any unexpected exception transitions an in-flight `pending` brief to `failed`
  and broadcasts `:brief_updated` so no brief can stick at `pending`.
  """

  use Oban.Worker,
    queue: :intelligence,
    max_attempts: 3,
    unique: [
      keys: [:document_id],
      states: [:available, :scheduled, :retryable],
      period: :infinity
    ]

  require Logger

  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.Accounts.User
  alias ZaimuTomo.DocumentEvidence
  alias ZaimuTomo.DocumentIntelligence
  alias ZaimuTomo.DocumentIntelligence.Briefs
  alias ZaimuTomo.DocumentIntelligence.Relationships
  alias ZaimuTomo.Langfuse
  alias ZaimuTomo.Repo

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(5)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"document_id" => document_id, "user_id" => user_id} = args}) do
    Langfuse.with_trace_parent(Map.get(args, "traceparent"), fn ->
      case Repo.get(User, user_id) do
        nil ->
          {:cancel, :user_deleted}

        %User{} = user ->
          scope = Scope.for_user(user)
          skip_interpretation? = Map.get(args, "skip_interpretation", false)
          run_pipeline(scope, document_id, skip_interpretation: skip_interpretation?)
      end
    end)
  end

  @doc """
  Executes the intelligence pipeline for one scoped document. Exposed for
  deterministic testing with injected `:interpreter_fn` / `:explainer_fn`.
  """
  @spec run_pipeline(Scope.t(), integer(), keyword()) :: :ok | {:cancel, atom()}
  def run_pipeline(%Scope{user: %{id: user_id}} = scope, document_id, opts \\ []) do
    case DocumentEvidence.fetch_text(scope, document_id) do
      {:error, :not_found} ->
        case Briefs.generate_brief(scope, document_id, opts) do
          {:ok, _brief} -> :ok
          {:error, :not_found} -> {:cancel, :document_deleted}
          {:error, _reason} -> :ok
        end

      {:ok, doc_text} ->
        unless Keyword.get(opts, :skip_interpretation, false) do
          _ = DocumentIntelligence.run_interpretation(doc_text, opts)
        end

        _ = Relationships.refresh_suggestions(scope, document_id)
        _ = Briefs.generate_brief(scope, document_id, opts)
        :ok
    end
  rescue
    exception ->
      Logger.warning(
        "[DocumentIntelligence] Pipeline failed for document #{document_id}: #{inspect(exception.__struct__)}"
      )

      Briefs.fail_if_pending(document_id, %{
        "type" => "pipeline_exception",
        "message" => "Draft explanation failed unexpectedly. Retry to try again."
      })

      DocumentIntelligence.broadcast(user_id, %{
        event: :brief_updated,
        document_id: document_id
      })

      :ok
  end
end
