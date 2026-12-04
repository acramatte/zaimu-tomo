defmodule ZaimuTomo.DocumentProcessing.Worker do
  @moduledoc """
  The OCR -> extraction pipeline for a single document.

  `run/1` executes one attempt and returns `{:ok, content} | {:error, reason}`.
  It persists a SUCCESS row itself, with its verification `pending` and a
  `DocumentProcessing.VerificationJob` enqueued in the same transaction, so a
  verifier retry never reruns OCR or extraction. It never persists a failure: the durable
  `ZaimuTomo.DocumentProcessing.OCRJob` decides whether and when to record a
  failure based on `ZaimuTomo.DocumentProcessing.ErrorClassification` and the
  attempt number, so retries never multiply failed rows.

  Every terminal write (success and failure rows) is serialized per document:
  inside its transaction it locks the document row and re-checks the latest
  extraction against the expected id from enqueue time, so overlapping
  executions cannot append two terminal rows. A changed document rolls back
  with `:already_processed`; a deleted one with `:document_deleted`.

  Both job enqueues are fail-open: a changeset-level enqueue failure commits
  the extraction with an `enqueue_failed` result (`verification_failed` for
  the verifier, a failed shadow for TypeSafe; each job insert is
  savepoint-isolated inside the success transaction), while a raised DB
  exception still rolls back the whole terminal write and surfaces to the
  durable `OCRJob` for retry.
  """

  alias ZaimuTomo.DocumentEvidence
  alias ZaimuTomo.DocumentIntelligence
  alias ZaimuTomo.DocumentIntelligence.Briefs
  alias ZaimuTomo.DocumentProcessing
  alias ZaimuTomo.DocumentProcessing.DocumentOCR
  alias ZaimuTomo.DocumentProcessing.ExtractedContentContext
  alias ZaimuTomo.DocumentProcessing.TemporaryFile
  alias ZaimuTomo.DocumentProcessing.VerificationJob
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Langfuse
  alias ZaimuTomo.Repo
  alias ZaimuTomo.Review
  alias ZaimuTomo.Storage
  import Ecto.Query, only: [from: 2]
  require Logger

  @doc """
  Runs one processing attempt for a self-contained command:

      %{document: %Document{}, currency_hint: String.t(), supersedes_extraction_id: id | nil}

  Returns `{:ok, %ExtractedContent{}}` when a success row was persisted,
  `{:error, :already_processed | :document_deleted}` when the terminal write
  was superseded or the document is gone, `{:error, {:after_ocr, reason, raw_ocr_response}}`
  when OCR succeeded but invoice extraction failed (so the caller can still
  persist the OCR source text on the terminal failure write), or `{:error, reason}`
  without persisting anything so the caller can retry or record a single failure.
  """
  def run(%{
        document: %{object_key: object_key} = document,
        currency_hint: currency_hint,
        supersedes_extraction_id: expected_extraction_id
      }) do
    Langfuse.trace_document_processing(document, fn ->
      trace_id = Langfuse.current_trace_id()

      case TemporaryFile.create(object_key) do
        {:ok, temporary_path} ->
          try do
            with {:ok, ^temporary_path} <- Storage.get_object(object_key, temporary_path),
                 {:ok, markdown, raw_llm_response} <- DocumentOCR.process(temporary_path) do
              case ZaimuTomo.LLMClient.extract_invoice_with_meta(markdown, currency_hint) do
                {:ok, extracted_data, extraction_meta} ->
                  persist_and_emit_success(
                    document,
                    extracted_data,
                    raw_llm_response,
                    trace_id,
                    currency_hint,
                    extraction_meta,
                    expected_extraction_id
                  )

                {:error, reason} ->
                  {:error, {:after_ocr, reason, raw_llm_response}}
              end
            end
          after
            File.rm(temporary_path)
          end

        {:error, posix} ->
          {:error, {:scratch_unavailable, posix}}
      end
    end)
  end

  @doc """
  Appends a success row with its pending review and verification, persists
  durable OCR source text whenever OCR pages are present, enqueues the
  `VerificationJob` (and the TypeSafe shadow / document-intelligence jobs),
  then broadcasts `:success`.
  """
  def persist_and_emit_success(
        document,
        extracted_data,
        raw_llm_response,
        trace_id,
        currency_hint,
        extraction_meta,
        expected_extraction_id \\ nil
      )
      when is_map(extraction_meta) do
    analysis = %{
      "processed_at" => DateTime.utc_now(),
      "extraction" => extraction_analysis(raw_llm_response, currency_hint, extraction_meta),
      "verification" => %{}
    }

    extraction_params = %{
      document_id: document.id,
      user_id: document.user_id,
      extracted_data: extracted_data,
      raw_llm_response: raw_llm_response,
      analysis: analysis,
      status: "success",
      trace_id: trace_id
    }

    Repo.transaction(fn ->
      lock_and_check_latest(document.id, expected_extraction_id)

      with {:ok, content} <- ExtractedContentContext.create_extracted_content(extraction_params),
           {:ok, _review_decision} <- Review.create_initial_decision(content) do
        # Both jobs are inserted in this transaction so neither can be lost
        # between commit and enqueue.
        enqueue_verification(content)
        enqueue_typesafe_shadow(content, currency_hint)
        persist_evidence_and_enqueue_intelligence(content, raw_llm_response)
        content
      else
        {:error, changeset} -> Repo.rollback({:persistence_failed, changeset.errors})
      end
    end)
    |> case do
      {:ok, content} ->
        DocumentProcessing.broadcast_event(:success, document.user_id, %{
          document_id: document.id,
          extraction_id: content.id,
          user_id: document.user_id,
          status: :completed,
          data: extracted_data,
          timestamp: DateTime.utc_now()
        })

        {:ok, content}

      {:error, :already_processed} ->
        {:error, :already_processed}

      {:error, :document_deleted} ->
        {:error, :document_deleted}

      {:error, {:persistence_failed, errors}} ->
        Logger.error(
          "[OCR] Failed to persist successful extraction for document #{document.id}: #{inspect(errors)}"
        )

        {:error, {:persistence_failed, errors}}
    end
  end

  @doc """
  Appends a failed extraction and its failed review decision, persists OCR
  source text (and enqueues document intelligence) when `raw_ocr_response` is
  provided in `opts`, then broadcasts `:failed`.

  Returns `{:error, :already_processed}` when a newer row exists than
  `expected_extraction_id`. With `unless_live_run: true`, which a discarded
  job's outcome passes, it also returns that when a live OCR job exists: Retry
  processing started that run after the discard and expects the current row.
  """
  def persist_and_emit_failure(document, error, expected_extraction_id \\ nil, opts \\ []) do
    raw_ocr_response = Keyword.get(opts, :raw_ocr_response)

    error_details = %{
      "type" => error_type(error),
      "message" => error_message(error),
      "stack_trace" => error_stack_trace(error),
      "timestamp" => DateTime.utc_now()
    }

    # Failed extractions persist an empty extracted-data embed because invoice
    # fields are unavailable when processing does not complete.
    extraction_params = %{
      document_id: document.id,
      user_id: document.user_id,
      # Empty map - will fail validation as expected
      extracted_data: %{},
      raw_llm_response: raw_ocr_response,
      analysis: %{
        "error" => "Extraction failed",
        "attempted_at" => DateTime.utc_now()
      },
      status: "failed",
      error_details: error_details
    }

    Repo.transaction(fn ->
      lock_and_check_latest(document.id, expected_extraction_id)

      if opts[:unless_live_run] && DocumentProcessing.live_job?(document.id),
        do: Repo.rollback(:already_processed)

      with {:ok, content} <- ExtractedContentContext.create_extracted_content(extraction_params),
           {:ok, _review_decision} <- Review.create_failed_decision(content, error) do
        maybe_persist_evidence_and_enqueue(content, raw_ocr_response)
        content
      else
        {:error, changeset} -> Repo.rollback({:persistence_failed, changeset.errors})
      end
    end)
    |> case do
      {:ok, content} ->
        DocumentProcessing.broadcast_event(:failed, document.user_id, %{
          document_id: document.id,
          extraction_id: content.id,
          user_id: document.user_id,
          status: :failed,
          error: error,
          timestamp: DateTime.utc_now()
        })

        {:ok, content}

      {:error, :already_processed} ->
        {:error, :already_processed}

      {:error, :document_deleted} ->
        {:error, :document_deleted}

      {:error, {:persistence_failed, errors}} ->
        Logger.error(
          "[OCR] Failed to persist failed extraction for document #{document.id}: #{inspect(errors)}"
        )

        {:error, {:persistence_failed, errors}}
    end
  end

  # Serialize one document's terminal write: lock the document row, then
  # re-check the latest extraction against the expected id from enqueue time.
  # An overlapping run that already appended a row rolls the transaction back
  # with :already_processed; a deleted document with :document_deleted.
  defp lock_and_check_latest(document_id, expected_extraction_id) do
    case Repo.one(from(d in Document, where: d.id == ^document_id, lock: "FOR UPDATE")) do
      nil ->
        Repo.rollback(:document_deleted)

      %Document{} ->
        case ExtractedContentContext.get_latest_by_document(document_id) do
          nil when is_nil(expected_extraction_id) -> :ok
          %{id: ^expected_extraction_id} -> :ok
          _newer -> Repo.rollback(:already_processed)
        end
    end
  end

  # A failed job insert must not fail the document: the extraction commits
  # with verification_failed (enqueue_failed), which means a human checks it.
  # Savepoint-isolated like the TypeSafe enqueue below.
  defp enqueue_verification(content) do
    Repo.query!("SAVEPOINT verification_enqueue")

    case content |> VerificationJob.new_for() |> Oban.insert() do
      {:ok, _job} ->
        Repo.query!("RELEASE SAVEPOINT verification_enqueue")

      {:error, %Ecto.Changeset{}} ->
        Repo.query!("ROLLBACK TO SAVEPOINT verification_enqueue")
        Logger.warning("[OCR] Verification enqueue failed for extraction #{content.id}")
        {:ok, _content} = VerificationJob.record_failure(content.id, "enqueue_failed", 0, 0)
    end

    :ok
  end

  # TypeSafe shadow runs are best-effort: a failed enqueue is recorded on the
  # row but never rolls back the invoice extraction. The currency hint is a
  # required argument — a missing hint is a caller bug, never a silent skip.
  #
  # Only ever called from inside the success transaction (the SAVEPOINT below
  # requires an open transaction; there is no fallback path). The job insert is
  # isolated with raw-SQL savepoints because Oban drops :mode from insert
  # options and Ecto nested transactions are not savepoints. Only a changeset
  # error is contained here: a raised exception rolls back the whole terminal
  # write and surfaces to the durable OCRJob for retry.
  defp enqueue_typesafe_shadow(content, currency_hint) when is_binary(currency_hint) do
    if ZaimuTomo.TypeSafeClient.enabled?() do
      Repo.query!("SAVEPOINT typesafe_enqueue")

      case ZaimuTomo.TypeSafeVerification.enqueue(%{
             extracted_content_id: content.id,
             currency_hint: currency_hint
           }) do
        {:ok, _job} ->
          Repo.query!("RELEASE SAVEPOINT typesafe_enqueue")
          :ok

        {:error, %Ecto.Changeset{}} ->
          Repo.query!("ROLLBACK TO SAVEPOINT typesafe_enqueue")

          Logger.warning("[TypeSafe] Shadow verification enqueue failed class=enqueue_failed",
            typesafe_error_class: "enqueue_failed"
          )

          _result =
            ExtractedContentContext.put_typesafe_shadow(content.id, %{
              "status" => "verification_failed",
              "error" => "enqueue_failed"
            })

          :ok
      end
    else
      Logger.debug("[TypeSafe] Shadow verification skipped")
    end
  end

  # Evidence persistence and intelligence job enqueueing are strictly fail-open:
  # neither may ever roll back or delay invoice extraction or failure recording.
  defp maybe_persist_evidence_and_enqueue(content, raw_ocr_response)
       when is_map(raw_ocr_response),
       do: persist_evidence_and_enqueue_intelligence(content, raw_ocr_response)

  defp maybe_persist_evidence_and_enqueue(_content, _raw_ocr_response), do: :ok

  defp persist_evidence_and_enqueue_intelligence(content, raw_ocr_response) do
    Repo.query!("SAVEPOINT document_evidence_persist")

    case DocumentEvidence.persist_from_ocr_response(content, raw_ocr_response) do
      {:ok, _doc_text} ->
        Repo.query!("RELEASE SAVEPOINT document_evidence_persist")
        Briefs.mark_stale_for_document(content.document_id)
        enqueue_intelligence(content)

      {:skip, _reason} ->
        Repo.query!("RELEASE SAVEPOINT document_evidence_persist")
        :ok

      {:error, reason} ->
        Repo.query!("ROLLBACK TO SAVEPOINT document_evidence_persist")

        Logger.warning(
          "[DocumentEvidence] Failed to persist OCR text for document #{content.document_id}: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp enqueue_intelligence(%{document_id: document_id, user_id: user_id})
       when is_integer(user_id) do
    Repo.query!("SAVEPOINT intelligence_enqueue")

    case DocumentIntelligence.enqueue_for_document(document_id, user_id) do
      {:ok, _job} ->
        Repo.query!("RELEASE SAVEPOINT intelligence_enqueue")
        :ok

      {:error, %Ecto.Changeset{}} ->
        Repo.query!("ROLLBACK TO SAVEPOINT intelligence_enqueue")

        Logger.warning(
          "[DocumentIntelligence] Intelligence job enqueue failed for document #{document_id}"
        )

        :ok
    end
  end

  defp enqueue_intelligence(_content), do: :ok

  # Error handling helper functions
  defp error_type(error) when is_tuple(error),
    do: elem(error, 0) |> to_string()

  defp error_type(error) when is_atom(error),
    do: Atom.to_string(error)

  defp error_type(_error),
    do: "unknown"

  defp error_message({_tag, %{reason: reason}}) when is_binary(reason), do: reason

  defp error_message(error) when is_tuple(error) do
    val = elem(error, 1)
    if is_binary(val), do: val, else: inspect(val)
  end

  defp error_message(error) when is_atom(error), do: Atom.to_string(error)
  defp error_message(error) when is_binary(error), do: error
  defp error_message(error), do: inspect(error)

  defp error_stack_trace(_error),
    do: []

  defp extraction_analysis(raw_llm_response, currency_hint, extraction_meta) do
    %{"currency_hint" => currency_hint}
    |> maybe_put_non_nil("ocr_model", ocr_model(raw_llm_response))
    |> Map.merge(extraction_meta)
  end

  defp ocr_model(%{"model" => model}) when is_binary(model) and model != "", do: model
  defp ocr_model(_raw), do: nil

  defp maybe_put_non_nil(map, _key, nil), do: map
  defp maybe_put_non_nil(map, key, value), do: Map.put(map, key, value)
end
