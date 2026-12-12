defmodule ZaimuTomo.DocumentProcessing do
  @moduledoc """
  The DocumentProcessing context.

  Builds durable OCR job commands that Oban dispatches. The enqueue is atomic
  with the document insert (see `ZaimuTomo.Documents.create_document/2`), so an
  upload can never exist without its processing job.

  Also owns the processing state of a document, the live run behind it
  (`live_runs/1`), and the scope-checked retry entry point for failed or stuck
  runs.
  """

  import Ecto.Query

  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentProcessing.ExtractedContent.ExtractedContent
  alias ZaimuTomo.DocumentProcessing.ExtractedContentContext
  alias ZaimuTomo.DocumentProcessing.OCRJob
  alias ZaimuTomo.DocumentProcessing.Run
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Repo

  @ocr_job_worker "ZaimuTomo.DocumentProcessing.OCRJob"
  @verification_job_worker "ZaimuTomo.DocumentProcessing.VerificationJob"
  @live_job_states ~w(available scheduled executing retryable)
  @event_kinds [:success, :failed, :retried, :attempt_failed, :verified]

  @typedoc """
  Processing state of a document:

    * `:processing` — a live OCR job exists (queued, scheduled or running)
    * `:stuck` — no extraction and no live job (the run was lost)
    * `:failed` — the latest extraction failed
    * `:extracted` — the latest extraction succeeded
  """
  @type processing_state :: :processing | :stuck | :failed | :extracted

  @doc """
  Subscribes the caller to the scope owner's processing events.

  Messages are the maps broadcast by `broadcast_event/3`: a run finished
  (`:success` / `:failed`), a retry was enqueued (`:retried`), an attempt
  of an OCR or verification job failed and Oban scheduled the next one
  (`:attempt_failed`), or the verifier's result was recorded (`:verified`).
  A `:failed` message without an `extraction_id` is a run that could not
  record its failure, so the document reads `:stuck`. Topics are per owner,
  so a subscriber never receives another user's extracted data.
  """
  @spec subscribe_events(Scope.t()) :: :ok | {:error, term()}
  def subscribe_events(%Scope{user: %{id: user_id}}) do
    Enum.find_value(@event_kinds, :ok, fn kind ->
      case Phoenix.PubSub.subscribe(ZaimuTomo.PubSub, event_topic(user_id, kind)) do
        :ok -> nil
        error -> error
      end
    end)
  end

  @doc false
  @spec broadcast_event(
          :success | :failed | :retried | :attempt_failed | :verified,
          integer(),
          map()
        ) ::
          :ok | {:error, term()}
  def broadcast_event(kind, user_id, payload) when kind in @event_kinds do
    Phoenix.PubSub.broadcast(ZaimuTomo.PubSub, event_topic(user_id, kind), payload)
  end

  defp event_topic(user_id, kind), do: "user:#{user_id}:document_processing:#{kind}"

  @doc """
  Builds the OCR job changeset for a document.

  The command is self-contained and resolved at enqueue time: the document id,
  a queue-time snapshot of the owner's base currency (`currency_hint`), and the
  latest extraction id to supersede (or `nil` when there is none). The worker
  pattern-matches this command and never queries Accounts. The job meta records
  the `trigger` (`:upload` or `:manual_retry`) for `live_runs/1`.
  """
  def ocr_job(%Document{} = document, currency_hint, supersedes_extraction_id, trigger \\ :upload) do
    OCRJob.new(
      %{
        document_id: document.id,
        currency_hint: currency_hint,
        supersedes_extraction_id: supersedes_extraction_id
      },
      meta: Run.job_meta(trigger)
    )
    |> Ecto.Changeset.unique_constraint(:args, name: :oban_jobs_one_live_ocr_job_per_document)
  end

  @doc """
  Returns the processing state of a document.
  """
  @spec processing_state(Document.t()) :: processing_state()
  def processing_state(%Document{} = document) do
    latest = ExtractedContentContext.get_latest_by_document(document.id)
    classify_state(live_job?(document.id), latest)
  end

  @doc """
  Returns the processing state of many documents at once.

  Same semantics as `processing_state/1`, but resolved with two queries
  (live jobs and latest extraction per document) regardless of how many ids are
  given. Use it wherever a list of documents needs their current state.
  """
  @spec processing_states([pos_integer()]) :: %{pos_integer() => processing_state()}
  def processing_states([]), do: %{}

  def processing_states(document_ids) when is_list(document_ids) do
    live_ids =
      live_jobs()
      |> where(
        [j],
        fragment("?->>'document_id'", j.args) in ^Enum.map(document_ids, &to_string/1)
      )
      |> select([j], fragment("?->>'document_id'", j.args))
      |> Repo.all()
      |> MapSet.new()

    latest_statuses =
      ExtractedContent
      |> where([ec], ec.document_id in ^document_ids)
      |> distinct([ec], ec.document_id)
      |> order_by([ec], asc: ec.document_id, desc: ec.inserted_at, desc: ec.id)
      |> select([ec], {ec.document_id, ec.status})
      |> Repo.all()
      |> Map.new()

    Map.new(document_ids, fn id ->
      latest = latest_statuses[id] && %{status: latest_statuses[id]}
      {id, classify_state(MapSet.member?(live_ids, to_string(id)), latest)}
    end)
  end

  @doc """
  Returns the live OCR run of each document that has one, as a `Run`.

  One query regardless of how many ids are given. A document without a live
  job has no entry; it has the same live jobs `processing_states/1` counts.
  """
  @spec live_runs([pos_integer()]) :: %{pos_integer() => Run.t()}
  def live_runs([]), do: %{}

  def live_runs(document_ids) when is_list(document_ids) do
    ids_by_text = Map.new(document_ids, &{to_string(&1), &1})

    live_jobs()
    |> where([j], fragment("?->>'document_id'", j.args) in ^Map.keys(ids_by_text))
    |> select([j], {fragment("?->>'document_id'", j.args), j})
    |> Repo.all()
    |> Map.new(fn {id_text, job} -> {ids_by_text[id_text], Run.from_job(job)} end)
  end

  @doc """
  Returns the live verification run of each document that has one, as a `Run`.

  A separate reader from `live_runs/1` on purpose: the document status and the
  "Retrying" pill read OCR jobs only, so a verifier retry never turns a
  document under review back into processing. One query regardless of how
  many ids are given.
  """
  @spec live_verification_runs([pos_integer()]) :: %{pos_integer() => Run.t()}
  def live_verification_runs([]), do: %{}

  def live_verification_runs(document_ids) when is_list(document_ids) do
    ids_by_text = Map.new(document_ids, &{to_string(&1), &1})

    from(j in Oban.Job,
      where: j.worker == @verification_job_worker and j.state in @live_job_states,
      where: fragment("?->>'document_id'", j.args) in ^Map.keys(ids_by_text),
      select: {fragment("?->>'document_id'", j.args), j}
    )
    |> Repo.all()
    |> Map.new(fn {id_text, job} -> {ids_by_text[id_text], Run.from_job(job)} end)
  end

  defp classify_state(true, _latest), do: :processing
  defp classify_state(false, nil), do: :stuck
  defp classify_state(false, %{status: "failed"}), do: :failed
  defp classify_state(false, %{status: "success"}), do: :extracted

  @doc """
  Retries processing for a document whose latest run failed or stalled.

  The document must be a persisted struct obtained through a scoped getter
  (e.g. `ZaimuTomo.Documents.get_document!/2`), matching the trust model of
  `ZaimuTomo.Documents.update_document/3`.
  Scope-checked: a document owned by another user returns `{:error, :not_found}`.
  Only `:failed` and `:stuck` are retryable; any other state returns
  `{:error, {:not_retryable, state}}`. The enqueue carries the latest extraction
  id as `supersedes_extraction_id` (nil when stuck), and failed rows are kept as
  history — the new run appends a row. An Oban uniqueness conflict counts as
  success: at most one live job can exist per document.
  """
  @spec retry_document(Scope.t(), Document.t()) ::
          {:ok, Oban.Job.t()} | {:error, :not_found | {:not_retryable, processing_state()}}
  def retry_document(%Scope{user: %{id: user_id}} = scope, %Document{user_id: user_id} = document) do
    case rerun(document.id, scope.user.base_currency, [:failed, :stuck], :manual_retry) do
      {:ok, job} ->
        broadcast_event(:retried, user_id, %{document_id: document.id, user_id: user_id})
        {:ok, job}

      error ->
        error
    end
  end

  def retry_document(%Scope{}, %Document{}), do: {:error, :not_found}

  @doc """
  Enqueues a recovery run for a document that is still stuck: no extraction
  row and no live job. Unscoped, for `Recovery`. Returns
  `{:error, {:not_retryable, state}}` when a terminal write or another run got
  there first.
  """
  @spec recover_stuck(pos_integer(), String.t()) ::
          {:ok, Oban.Job.t()} | {:error, :not_found | {:not_retryable, processing_state()}}
  def recover_stuck(document_id, currency_hint),
    do: rerun(document_id, currency_hint, [:stuck], :upload)

  # The terminal writes take this lock too, so the state checked here cannot
  # change before the job that supersedes the latest row is inserted.
  defp rerun(document_id, currency_hint, allowed_states, trigger) do
    Repo.transact(fn ->
      with %Document{} = document <-
             Repo.one(from d in Document, where: d.id == ^document_id, lock: "FOR UPDATE"),
           latest = ExtractedContentContext.get_latest_by_document(document_id),
           state = classify_state(live_job?(document_id), latest),
           :ok <- ensure_allowed(state, allowed_states),
           {:ok, job} <-
             Oban.insert(ocr_job(document, currency_hint, latest && latest.id, trigger)) do
        ZaimuTomo.Notifications.clear_failure(document)
        {:ok, {job, document.user_id}}
      else
        nil -> {:error, :not_found}
        error -> error
      end
    end)
    |> case do
      {:error, %Ecto.Changeset{}} ->
        {:error, {:not_retryable, :processing}}

      {:ok, {job, user_id}} ->
        ZaimuTomo.Notifications.changed(user_id, :resolved)
        {:ok, job}

      result ->
        result
    end
  end

  defp ensure_allowed(state, allowed_states) do
    if state in allowed_states, do: :ok, else: {:error, {:not_retryable, state}}
  end

  @doc """
  Returns true when a live OCR job exists for the document.
  """
  @spec live_job?(pos_integer()) :: boolean()
  def live_job?(document_id) do
    # Same safe text comparison as Recovery.list_stuck/0: no ::bigint cast on
    # job args, so a malformed job (missing or non-numeric document_id) is
    # simply not a match and never raises.
    live_jobs()
    |> where([j], fragment("?->>'document_id' = ?", j.args, ^to_string(document_id)))
    |> limit(1)
    |> Repo.one()
    |> case do
      %Oban.Job{} -> true
      nil -> false
    end
  end

  @doc """
  Base query over live OCR jobs (worker + states that still count as in-flight).
  """
  @spec live_jobs() :: Ecto.Query.t()
  def live_jobs do
    from j in Oban.Job,
      where: j.worker == @ocr_job_worker,
      where: j.state in @live_job_states
  end
end
