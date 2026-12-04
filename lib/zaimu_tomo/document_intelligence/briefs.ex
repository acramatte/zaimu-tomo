defmodule ZaimuTomo.DocumentIntelligence.Briefs do
  @moduledoc """
  Orchestrates generation, retrieval, stale invalidation, and user feedback for
  cited Document Briefs.

  A brief becomes `stale` whenever its source text, effective interpretation,
  matter membership, or confirmed/rejected relationships change, or when a
  cited source document is deleted. `get_brief/2` re-verifies every citation
  against the current user's persisted documents and excerpts before returning
  hydrated evidence links so deleted or foreign sources are never linked.
  """

  import Ecto.Query, warn: false

  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentEvidence
  alias ZaimuTomo.DocumentIntelligence
  alias ZaimuTomo.DocumentIntelligence.BriefContract
  alias ZaimuTomo.DocumentIntelligence.DocumentBrief
  alias ZaimuTomo.DocumentIntelligence.EvidencePack
  alias ZaimuTomo.Documents
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Langfuse
  alias ZaimuTomo.LLMClient
  alias ZaimuTomo.Repo

  @doc """
  Fetches the current brief for `document_id` scoped to `scope.user`, hydrating
  citations with verified document filenames and excerpt snippets.

  If a `ready` brief cites a document or excerpt that has since been deleted,
  it is marked `stale` and returned with `status: "stale"` and `content: nil`
  so the UI never displays stale content or broken links.
  """
  @spec get_brief(Scope.t(), integer() | String.t()) ::
          %{brief: DocumentBrief.t() | nil, citations_by_excerpt_id: map()}
  def get_brief(%Scope{user: %{id: user_id}} = scope, document_id) do
    case Repo.get_by(DocumentBrief, document_id: document_id, user_id: user_id) do
      nil ->
        %{brief: nil, citations_by_excerpt_id: %{}}

      %DocumentBrief{status: "ready", content: content} = brief when is_map(content) ->
        hydrate_ready_brief(scope, brief, content)

      %DocumentBrief{} = brief ->
        %{brief: brief, citations_by_excerpt_id: %{}}
    end
  end

  defp hydrate_ready_brief(scope, brief, content) do
    evidence = Map.get(content, "evidence", [])
    cited_excerpt_ids = evidence |> Enum.map(& &1["text_excerpt_id"]) |> Enum.uniq()
    cited_doc_ids = evidence |> Enum.map(& &1["document_id"]) |> Enum.uniq()

    excerpts = DocumentEvidence.fetch_excerpts_by_ids(scope, cited_excerpt_ids)
    excerpts_by_id = Map.new(excerpts, &{&1.id, &1})

    docs_by_id =
      if cited_doc_ids == [] do
        %{}
      else
        from(d in Document,
          where: d.user_id == ^scope.user.id and d.id in ^cited_doc_ids,
          select: {d.id, d}
        )
        |> Repo.all()
        |> Map.new()
      end

    valid_citations? =
      Enum.all?(evidence, fn item ->
        ex = Map.get(excerpts_by_id, item["text_excerpt_id"])
        doc = Map.get(docs_by_id, item["document_id"])
        not is_nil(ex) and not is_nil(doc) and ex.document_text.document_id == doc.id
      end)

    if valid_citations? do
      citations =
        Map.new(excerpts, fn ex ->
          doc = Map.fetch!(docs_by_id, ex.document_text.document_id)

          {ex.id,
           %{
             text_excerpt_id: ex.id,
             document_id: doc.id,
             filename: doc.filename,
             page_number: ex.page_number,
             body: ex.body
           }}
        end)

      %{brief: brief, citations_by_excerpt_id: citations}
    else
      mark_stale_for_document(brief.document_id)
      %{brief: %{brief | status: "stale", content: nil}, citations_by_excerpt_id: %{}}
    end
  end

  @doc """
  Marks an existing brief as `pending` while regeneration is in flight.
  """
  @spec mark_pending(Scope.t(), integer()) :: {:ok, DocumentBrief.t()} | {:error, term()}
  def mark_pending(%Scope{user: %{id: user_id}} = scope, document_id) do
    with {:ok, _doc} <- Documents.fetch_document(scope, document_id) do
      upsert_brief(document_id, user_id, %{
        status: "pending",
        content: nil,
        error_details: nil,
        retrieval_snapshot: %{}
      })
    end
  end

  @doc """
  Marks the current brief for `document_id` as `stale` if one exists in `ready`
  or `failed` state.
  """
  @spec mark_stale_for_document(integer()) :: :ok
  def mark_stale_for_document(document_id) when is_integer(document_id) do
    mark_stale_for_documents([document_id])
  end

  @doc """
  Marks existing `ready` or `failed` briefs for a list of document IDs as
  `stale`.
  """
  @spec mark_stale_for_documents([integer()]) :: :ok
  def mark_stale_for_documents([]), do: :ok

  def mark_stale_for_documents(document_ids) when is_list(document_ids) do
    ids = document_ids |> Enum.filter(&is_integer/1) |> Enum.uniq()

    if ids != [] do
      now = DateTime.utc_now(:second)

      from(b in DocumentBrief,
        where: b.document_id in ^ids and b.status in ["ready", "failed"]
      )
      |> Repo.update_all(set: [status: "stale", updated_at: now])
    end

    :ok
  end

  @doc """
  Marks briefs belonging to `scope.user` that referenced `deleted_document_id`
  in their `retrieval_snapshot` (or via relationships/matters) as `stale`.
  Called before deleting a document so no surviving brief links to a deleted
  source.
  """
  @spec invalidate_briefs_referencing_document(Scope.t(), integer()) :: :ok
  def invalidate_briefs_referencing_document(%Scope{user: %{id: user_id}}, deleted_document_id)
      when is_integer(deleted_document_id) do
    now = DateTime.utc_now(:second)

    from(b in DocumentBrief,
      where: b.user_id == ^user_id and b.document_id != ^deleted_document_id,
      where: b.status in ["ready", "failed"],
      where:
        fragment(
          "? -> 'candidate_document_ids' @> ?::jsonb",
          b.retrieval_snapshot,
          ^Jason.encode!([deleted_document_id])
        )
    )
    |> Repo.update_all(set: [status: "stale", updated_at: now])

    :ok
  end

  @doc """
  Generates and persists a cited brief for `document_id` strictly within
  `scope.user`.

  Options:

    * `:explainer_fn` — injectable `(payload_map -> {:ok, candidate_map, meta} | {:error, reason})`
      used by tests; defaults to `&LLMClient.explain_document/1`.
    * `:evidence_pack_opts` — optional caps forwarded to `EvidencePack.build/3`.
  """
  @spec generate_brief(Scope.t(), integer(), keyword()) ::
          {:ok, DocumentBrief.t()} | {:error, term()}
  def generate_brief(%Scope{user: %{id: user_id}} = scope, document_id, opts \\ []) do
    explainer_fn = Keyword.get(opts, :explainer_fn, &LLMClient.explain_document/1)
    pack_opts = Keyword.get(opts, :evidence_pack_opts, [])

    with {:ok, pack} <- EvidencePack.build(scope, document_id, pack_opts) do
      result =
        if pack.excerpts == [] do
          persist_ready(
            document_id,
            user_id,
            BriefContract.insufficient_evidence_brief(pack),
            pack.retrieval_snapshot,
            %{"mode" => "insufficient_evidence"}
          )
        else
          run_explainer_and_persist(document_id, user_id, pack, explainer_fn)
        end

      DocumentIntelligence.broadcast(user_id, %{
        event: :brief_updated,
        document_id: document_id
      })

      result
    end
  end

  defp run_explainer_and_persist(document_id, user_id, pack, explainer_fn) do
    payload = EvidencePack.to_prompt_payload(pack)

    span_attrs = %{
      "document_id" => to_string(document_id),
      "candidate_document_count" => length(pack.related_documents),
      "excerpt_count" => length(pack.excerpts),
      "total_tokens" => pack.retrieval_snapshot["total_tokens"]
    }

    Langfuse.trace_intelligence_span("explain-document", span_attrs, fn ->
      explainer_fn
      |> safely_call_explainer(payload)
      |> handle_explainer_result(document_id, user_id, pack)
    end)
  end

  defp handle_explainer_result({:ok, candidate, meta}, document_id, user_id, pack)
       when is_map(candidate) do
    case BriefContract.validate(candidate, pack) do
      {:ok, valid_content} ->
        persist_ready(
          document_id,
          user_id,
          valid_content,
          pack.retrieval_snapshot,
          sanitize_metadata(meta)
        )

      {:error, {:invalid_brief, reasons}} ->
        persist_failed(
          document_id,
          user_id,
          pack.retrieval_snapshot,
          %{
            "type" => "invalid_brief",
            "message" =>
              "Could not verify every claim in the draft explanation against source excerpts.",
            "reasons" => Enum.take(reasons, 5)
          },
          sanitize_metadata(meta)
        )
    end
  end

  defp handle_explainer_result({:error, reason}, document_id, user_id, pack) do
    persist_failed(
      document_id,
      user_id,
      pack.retrieval_snapshot,
      %{
        "type" => error_type(reason),
        "message" => "Draft explanation could not be generated right now. Retry to try again."
      },
      nil
    )
  end

  defp safely_call_explainer(explainer_fn, payload) do
    case explainer_fn.(payload) do
      {:ok, candidate, meta} when is_map(candidate) and is_map(meta) ->
        {:ok, candidate, meta}

      {:ok, candidate} when is_map(candidate) ->
        {:ok, candidate, %{}}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected_explainer_return, inspect(other)}}
    end
  rescue
    exception -> {:error, {:exception, exception.__struct__}}
  end

  defp persist_ready(document_id, user_id, content, retrieval_snapshot, model_metadata) do
    upsert_brief(document_id, user_id, %{
      status: "ready",
      content: content,
      retrieval_snapshot: retrieval_snapshot,
      model_metadata: model_metadata,
      error_details: nil,
      generated_at: DateTime.utc_now(:second),
      feedback_helpful: nil,
      feedback_recorded_at: nil
    })
  end

  defp persist_failed(document_id, user_id, retrieval_snapshot, error_details, model_metadata) do
    upsert_brief(document_id, user_id, %{
      status: "failed",
      content: nil,
      retrieval_snapshot: retrieval_snapshot,
      model_metadata: model_metadata,
      error_details: error_details,
      generated_at: nil
    })
  end

  defp upsert_brief(document_id, user_id, attrs) do
    full_attrs = Map.merge(attrs, %{document_id: document_id, user_id: user_id})

    case Repo.get_by(DocumentBrief, document_id: document_id) do
      nil ->
        %DocumentBrief{}
        |> DocumentBrief.changeset(full_attrs)
        |> Repo.insert()

      %DocumentBrief{} = existing ->
        existing
        |> DocumentBrief.changeset(full_attrs)
        |> Repo.update()
    end
  end

  @doc """
  Records scoped user feedback (`helpful?: true | false`) on a document's
  current brief and forwards a score to Langfuse when enabled (no-op when
  disabled).
  """
  @spec record_feedback(Scope.t(), integer(), boolean()) ::
          {:ok, DocumentBrief.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def record_feedback(%Scope{user: %{id: user_id}}, document_id, helpful?)
      when is_boolean(helpful?) do
    case Repo.get_by(DocumentBrief, document_id: document_id, user_id: user_id) do
      nil ->
        {:error, :not_found}

      %DocumentBrief{} = brief ->
        with {:ok, updated} <-
               brief |> DocumentBrief.feedback_changeset(helpful?) |> Repo.update() do
          maybe_send_langfuse_score(updated, helpful?)
          {:ok, updated}
        end
    end
  end

  defp maybe_send_langfuse_score(%DocumentBrief{} = brief, helpful?) do
    trace_id = get_in(brief.model_metadata || %{}, ["trace_id"])

    if is_binary(trace_id) and trace_id != "" do
      _ = Langfuse.create_brief_score(trace_id, if(helpful?, do: 1, else: 0))
    end

    :ok
  end

  # Never persist hidden chain-of-thought or raw provider bodies in provenance.
  defp sanitize_metadata(meta) when is_map(meta) do
    meta
    |> Map.take([
      "explainer_model",
      "explainer_backend",
      "prompt_name",
      "prompt_version",
      "trace_id",
      "mode",
      "usage"
    ])
    |> maybe_put_trace_id()
  end

  defp maybe_put_trace_id(meta) do
    case Langfuse.current_trace_id() do
      nil -> meta
      trace_id -> Map.put_new(meta, "trace_id", trace_id)
    end
  end

  defp error_type({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp error_type(tag) when is_atom(tag), do: Atom.to_string(tag)
  defp error_type(_), do: "explainer_failed"
end
