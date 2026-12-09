defmodule ZaimuTomo.DocumentIntelligence do
  @moduledoc """
  Scoped context for structured document interpretation, precedence rules
  between user corrections and machine drafts, and background `:intelligence`
  job scheduling.

  User corrections are persisted as separate `source: "user"` rows while
  preserving `source: "machine"` history for audit. `get_effective_interpretation/2`
  computes the authoritative effective view (user non-nil overrides layered over
  the latest ready machine interpretation) so templates never implement
  precedence logic inline.
  """

  import Ecto.Query, warn: false

  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentEvidence.DocumentText
  alias ZaimuTomo.DocumentIntelligence.Briefs
  alias ZaimuTomo.DocumentIntelligence.DocumentInterpretation
  alias ZaimuTomo.DocumentIntelligence.Worker
  alias ZaimuTomo.Documents
  alias ZaimuTomo.Langfuse
  alias ZaimuTomo.LLMClient
  alias ZaimuTomo.Repo

  @live_job_states ~w(available scheduled executing retryable)

  @doc """
  Returns `true` when automatic post-OCR document intelligence is enabled
  (`DOCUMENT_INTELLIGENCE_ENABLED`, default `true` in dev/prod, `false` in test).
  """
  @spec enabled?() :: boolean()
  def enabled? do
    Application.get_env(:zaimu_tomo, :document_intelligence_enabled, true) == true
  end

  @doc "Subscribes the caller to scoped document-intelligence updates."
  @spec subscribe(Scope.t()) :: :ok | {:error, term()}
  def subscribe(%Scope{user: %{id: user_id}}) do
    Phoenix.PubSub.subscribe(ZaimuTomo.PubSub, topic(user_id))
  end

  @doc false
  @spec broadcast(integer(), map()) :: :ok | {:error, term()}
  def broadcast(user_id, payload) when is_integer(user_id) and is_map(payload) do
    Phoenix.PubSub.broadcast(ZaimuTomo.PubSub, topic(user_id), payload)
  end

  defp topic(user_id), do: "user:#{user_id}:document_intelligence"

  @doc """
  Enqueues the fail-open `:intelligence` job for `document_id`.

  When `DOCUMENT_INTELLIGENCE_ENABLED` is `false`, automatic background calls
  return `{:ok, :disabled}` without inserting an Oban job; explicit user actions
  (`Refresh brief` / `Retry brief`) pass `force: true` to run on demand.
  Args carry IDs and optional traceparent only — never OCR text.
  """
  @spec enqueue_for_document(integer(), integer(), keyword()) ::
          {:ok, Oban.Job.t() | :disabled} | {:error, Ecto.Changeset.t()}
  def enqueue_for_document(document_id, user_id, opts \\ [])
      when is_integer(document_id) and is_integer(user_id) do
    if Keyword.get(opts, :force, false) or enabled?() do
      %{
        "document_id" => document_id,
        "user_id" => user_id,
        "skip_interpretation" => Keyword.get(opts, :skip_interpretation, false),
        "traceparent" => Langfuse.traceparent()
      }
      |> Worker.new()
      |> Oban.insert()
    else
      {:ok, :disabled}
    end
  end

  @doc """
  Returns `true` when a `ZaimuTomo.DocumentIntelligence.Worker` job is currently
  queued, scheduled, executing, or retryable for `document_id`.
  """
  @spec live_job?(integer()) :: boolean()
  def live_job?(document_id) when is_integer(document_id) do
    Repo.exists?(
      from(j in Oban.Job,
        where:
          j.worker == "ZaimuTomo.DocumentIntelligence.Worker" and
            j.state in ^@live_job_states and
            fragment("(? ->> 'document_id')::bigint = ?", j.args, ^document_id)
      )
    )
  end

  @doc """
  Returns the effective interpretation for `document_id` within `scope.user`.

  Precedence rule:

    1. The latest ready `user` interpretation wins for every field it sets;
       unchanged (`nil` / empty-list) fields inherit from the latest ready
       `machine` interpretation so partial user corrections never erase
       unchanged machine facts.
    2. Otherwise the latest ready `machine` interpretation wins.
    3. Otherwise `effective` is `nil`.

  Also returns the separate `machine`, `user`, and `latest_machine` rows for
  provenance display and failure state rendering.
  """
  @spec get_effective_interpretation(Scope.t(), integer() | String.t()) :: %{
          effective: DocumentInterpretation.t() | nil,
          machine: DocumentInterpretation.t() | nil,
          user: DocumentInterpretation.t() | nil,
          latest_machine: DocumentInterpretation.t() | nil
        }
  def get_effective_interpretation(%Scope{user: %{id: user_id}}, document_id) do
    rows =
      from(di in DocumentInterpretation,
        where: di.user_id == ^user_id and di.document_id == ^document_id,
        order_by: [desc: di.inserted_at, desc: di.id]
      )
      |> Repo.all()

    user_ready = Enum.find(rows, &(&1.source == "user" and &1.status == "ready"))
    machine_ready = Enum.find(rows, &(&1.source == "machine" and &1.status == "ready"))
    latest_machine = Enum.find(rows, &(&1.source == "machine"))

    %{
      effective: merge_effective(user_ready, machine_ready),
      machine: machine_ready,
      user: user_ready,
      latest_machine: latest_machine
    }
  end

  defp merge_effective(nil, nil), do: nil
  defp merge_effective(nil, machine), do: machine
  defp merge_effective(user, nil), do: user

  defp merge_effective(%DocumentInterpretation{} = user, %DocumentInterpretation{} = machine) do
    %DocumentInterpretation{
      user
      | document_role: user.document_role || machine.document_role,
        document_date: user.document_date || machine.document_date,
        issuer: user.issuer || machine.issuer,
        subject_label: user.subject_label || machine.subject_label,
        reference_numbers: non_empty_or(user.reference_numbers, machine.reference_numbers),
        periods: non_empty_or(user.periods, machine.periods),
        obligations: non_empty_or(user.obligations, machine.obligations)
    }
  end

  defp non_empty_or([_ | _] = preferred, _fallback), do: preferred
  defp non_empty_or(_empty, fallback), do: fallback || []

  @doc """
  Lists all interpretation rows (machine and user audit history) for a scoped
  document, newest first.
  """
  @spec list_interpretations(Scope.t(), integer() | String.t()) :: [DocumentInterpretation.t()]
  def list_interpretations(%Scope{user: %{id: user_id}}, document_id) do
    from(di in DocumentInterpretation,
      where: di.user_id == ^user_id and di.document_id == ^document_id,
      order_by: [desc: di.inserted_at, desc: di.id]
    )
    |> Repo.all()
  end

  @doc """
  Persists a validated machine interpretation for a `DocumentText` row,
  transitioning any prior active machine row to `superseded` and marking any
  existing brief `stale`.
  """
  @spec record_machine_interpretation(DocumentText.t(), map(), map()) ::
          {:ok, DocumentInterpretation.t()} | {:error, Ecto.Changeset.t()}
  def record_machine_interpretation(%DocumentText{} = doc_text, attrs, model_metadata \\ %{})
      when is_map(attrs) do
    Repo.transact(fn ->
      supersede_active(doc_text.document_id, doc_text.user_id, "machine")

      insert_attrs =
        attrs
        |> stringify_keys()
        |> Map.merge(%{
          "document_id" => doc_text.document_id,
          "document_text_id" => doc_text.id,
          "user_id" => doc_text.user_id,
          "model_metadata" => sanitize_model_metadata(model_metadata)
        })

      with {:ok, interp} <-
             insert_attrs |> DocumentInterpretation.machine_ready_changeset() |> Repo.insert() do
        _ = Briefs.mark_stale_for_document(doc_text.document_id)
        {:ok, interp}
      end
    end)
    |> tap_broadcast(doc_text.user_id, doc_text.document_id)
  end

  @doc """
  Persists a durable `failed` machine interpretation row without altering
  invoice extraction or review state, superseding any prior active machine row.
  """
  @spec record_failed_machine_interpretation(DocumentText.t(), map(), map() | nil) ::
          {:ok, DocumentInterpretation.t()} | {:error, Ecto.Changeset.t()}
  def record_failed_machine_interpretation(
        %DocumentText{} = doc_text,
        error_details,
        model_metadata \\ nil
      ) do
    Repo.transact(fn ->
      supersede_active(doc_text.document_id, doc_text.user_id, "machine")

      %{
        document_id: doc_text.document_id,
        document_text_id: doc_text.id,
        user_id: doc_text.user_id,
        error_details: error_details,
        model_metadata: sanitize_model_metadata(model_metadata)
      }
      |> DocumentInterpretation.machine_failed_changeset()
      |> Repo.insert()
    end)
    |> tap_broadcast(doc_text.user_id, doc_text.document_id)
  end

  @doc """
  Saves a user correction/override as a new `source: "user", status: "ready"`
  row, preserving all `source: "machine"` rows untouched.

  Marks the document's brief `stale` and enqueues regeneration (`skip_interpretation: true`)
  when automatic intelligence is enabled, unless `enqueue_brief: false` is passed.
  """
  @spec save_user_interpretation(Scope.t(), integer() | String.t(), map(), keyword()) ::
          {:ok, DocumentInterpretation.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def save_user_interpretation(
        %Scope{user: %{id: user_id}} = scope,
        document_id,
        attrs,
        opts \\ []
      )
      when is_map(attrs) do
    with {:ok, document} <- Documents.fetch_document(scope, document_id),
         {:ok, interp} <- insert_user_interpretation(document.id, user_id, attrs) do
      if Keyword.get(opts, :enqueue_brief, true) do
        _ = enqueue_for_document(document.id, user_id, skip_interpretation: true)
      end

      broadcast(user_id, %{event: :interpretation_updated, document_id: document.id})
      {:ok, interp}
    end
  end

  defp insert_user_interpretation(document_id, user_id, attrs) do
    Repo.transact(fn ->
      supersede_active(document_id, user_id, "user")

      insert_attrs =
        attrs
        |> stringify_keys()
        |> Map.merge(%{
          "document_id" => document_id,
          "user_id" => user_id
        })

      insert_user_and_stale_brief(document_id, insert_attrs)
    end)
  end

  defp insert_user_and_stale_brief(document_id, insert_attrs) do
    case insert_attrs |> DocumentInterpretation.user_ready_changeset() |> Repo.insert() do
      {:ok, interp} ->
        _ = Briefs.mark_stale_for_document(document_id)
        {:ok, interp}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Runs the `:interpreter` role on `doc_text`, validates its structured output,
  and persists either a `ready` or durable `failed` machine interpretation.
  """
  @spec run_interpretation(DocumentText.t(), keyword()) ::
          {:ok, DocumentInterpretation.t()} | {:error, term()}
  def run_interpretation(%DocumentText{} = doc_text, opts \\ []) do
    interpreter_fn = Keyword.get(opts, :interpreter_fn, &LLMClient.interpret_document/1)

    span_attrs = %{
      "document_id" => to_string(doc_text.document_id),
      "document_text_id" => to_string(doc_text.id),
      "excerpt_count" => length(Map.get(doc_text, :excerpts) || [])
    }

    Langfuse.trace_intelligence_span("interpret-document", span_attrs, fn ->
      interpreter_fn
      |> safely_call_interpreter(doc_text.body)
      |> persist_interpreter_result(doc_text)
    end)
  end

  defp persist_interpreter_result({:ok, payload, meta}, doc_text) do
    if DocumentInterpretation.payload_changeset(payload).valid? do
      record_machine_interpretation(doc_text, payload, meta)
    else
      record_failed_machine_interpretation(
        doc_text,
        %{
          "type" => "validation_failed",
          "message" => "Interpreter returned an invalid structured payload."
        },
        meta
      )
    end
  end

  defp persist_interpreter_result({:error, reason}, doc_text) do
    record_failed_machine_interpretation(
      doc_text,
      %{
        "type" => error_type(reason),
        "message" => "Document interpretation could not be completed."
      },
      nil
    )
  end

  defp safely_call_interpreter(interpreter_fn, body) do
    case interpreter_fn.(body) do
      {:ok, payload, meta} when is_map(payload) and is_map(meta) -> {:ok, payload, meta}
      {:ok, payload} when is_map(payload) -> {:ok, payload, %{}}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_interpreter_return, inspect(other)}}
    end
  rescue
    exception -> {:error, {:exception, exception.__struct__}}
  end

  defp supersede_active(document_id, user_id, source) do
    case Repo.one(
           from(di in DocumentInterpretation,
             where:
               di.document_id == ^document_id and
                 di.user_id == ^user_id and
                 di.source == ^source and
                 di.status in ["ready", "failed"],
             lock: "FOR UPDATE"
           )
         ) do
      nil ->
        :ok

      %DocumentInterpretation{} = active ->
        {:ok, _} =
          active
          |> DocumentInterpretation.supersede_interpretation_changeset()
          |> Repo.update()

        :ok
    end
  end

  defp sanitize_model_metadata(nil), do: nil

  defp sanitize_model_metadata(meta) when is_map(meta) do
    Map.take(meta, [
      "interpreter_model",
      "interpreter_backend",
      "prompt_name",
      "prompt_version",
      "source_excerpt_ids",
      "usage"
    ])
  end

  defp tap_broadcast({:ok, _} = result, user_id, document_id) do
    broadcast(user_id, %{event: :interpretation_updated, document_id: document_id})
    result
  end

  defp tap_broadcast(other, _user_id, _document_id), do: other

  defp stringify_keys(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp error_type({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp error_type(tag) when is_atom(tag), do: Atom.to_string(tag)
  defp error_type(_), do: "interpreter_failed"
end
