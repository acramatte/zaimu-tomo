defmodule ZaimuTomo.DocumentIntelligence.EvidencePack do
  @moduledoc """
  Bounded, strictly user-scoped retrieval assembly for Document Brief
  generation.

  Retrieval follows a deterministic, explainable priority order:

    1. The source document itself (effective interpretation, contextual facts,
       and top excerpts).
    2. Confirmed direct relationships and confirmed matter co-members.
    3. Exact normalized reference-number matches across the user's documents.
    4. Structured compatibility matches (same issuer / subject) and suggested
       relationships (explicitly marked `suggested`, never `confirmed`).
    5. PostgreSQL FTS candidates over persisted OCR text.

  Hard caps on candidate documents, excerpts, total bytes, and estimated tokens
  are enforced before any prompt leaves the application.
  """

  import Ecto.Query, warn: false

  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentEvidence
  alias ZaimuTomo.DocumentEvidence.DocumentText
  alias ZaimuTomo.DocumentIntelligence
  alias ZaimuTomo.DocumentIntelligence.DocumentInterpretation
  alias ZaimuTomo.DocumentIntelligence.DuplicateSeeds
  alias ZaimuTomo.Documents
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Matters
  alias ZaimuTomo.Repo

  @max_candidate_documents 20
  @max_excerpts 40
  @max_total_bytes 32_000
  @max_token_estimate 8_000
  @source_excerpt_limit 12
  @related_excerpt_limit 4

  @enforce_keys [
    :source_document,
    :source_text,
    :source_interpretation,
    :source_contextual_facts,
    :related_documents,
    :relationships,
    :matters,
    :excerpts,
    :allowed_document_ids,
    :allowed_excerpt_ids,
    :excerpt_to_document,
    :confirmed_related_document_ids,
    :retrieval_snapshot
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{}

  @doc "Returns the documented retrieval caps enforced by `build/3`."
  @spec limits() :: map()
  def limits do
    %{
      max_candidate_documents: @max_candidate_documents,
      max_excerpts: @max_excerpts,
      max_total_bytes: @max_total_bytes,
      max_token_estimate: @max_token_estimate
    }
  end

  @doc """
  Builds a bounded, user-scoped `EvidencePack` for `document_id`.

  Returns `{:error, :not_found}` when the document does not exist or belongs to
  another user.
  """
  @spec build(Scope.t(), integer(), keyword()) :: {:ok, t()} | {:error, :not_found}
  def build(%Scope{} = scope, document_id, opts \\ []) do
    max_docs =
      opts
      |> Keyword.get(:max_candidate_documents, @max_candidate_documents)
      |> min(@max_candidate_documents)

    max_excerpts = opts |> Keyword.get(:max_excerpts, @max_excerpts) |> min(@max_excerpts)
    max_bytes = opts |> Keyword.get(:max_total_bytes, @max_total_bytes) |> min(@max_total_bytes)

    max_tokens =
      opts |> Keyword.get(:max_token_estimate, @max_token_estimate) |> min(@max_token_estimate)

    with {:ok, source_doc} <- Documents.fetch_document(scope, document_id) do
      source_text = DocumentEvidence.get_latest_text(scope, source_doc.id)

      %{effective: source_interp} =
        DocumentIntelligence.get_effective_interpretation(scope, source_doc.id)

      source_facts = DuplicateSeeds.contextual_facts(scope, source_doc.id)

      relationships = Matters.list_relationships_for_document(scope, source_doc.id)
      matters = Matters.list_matters_for_document(scope, source_doc.id)

      {candidate_entries, confirmed_related_ids} =
        collect_candidates(scope, source_doc, source_interp, relationships, matters, max_docs)

      related_docs = load_related_documents(scope, candidate_entries)

      {excerpts, stats} =
        select_excerpts(
          source_doc,
          source_text,
          related_docs,
          max_excerpts,
          max_bytes,
          max_tokens
        )

      excerpt_to_doc = Map.new(excerpts, &{&1.text_excerpt_id, &1.document_id})

      allowed_doc_ids =
        [source_doc.id | Enum.map(related_docs, & &1.document.id)]
        |> MapSet.new()

      snapshot = %{
        "source_document_id" => source_doc.id,
        "source_document_text_id" => source_text && source_text.id,
        "source_interpretation_id" => source_interp && source_interp.id,
        "candidate_document_ids" => Enum.map(related_docs, & &1.document.id),
        "selected_excerpt_ids" => Enum.map(excerpts, & &1.text_excerpt_id),
        "relationship_ids" => Enum.map(relationships, & &1.id),
        "matter_ids" => Enum.map(matters, & &1.matter.id),
        "total_bytes" => stats.bytes,
        "total_tokens" => stats.tokens,
        "limits" => %{
          "max_candidate_documents" => max_docs,
          "max_excerpts" => max_excerpts,
          "max_total_bytes" => max_bytes,
          "max_token_estimate" => max_tokens
        }
      }

      {:ok,
       %__MODULE__{
         source_document: source_doc,
         source_text: source_text,
         source_interpretation: source_interp,
         source_contextual_facts: source_facts,
         related_documents: related_docs,
         relationships: relationships,
         matters: matters,
         excerpts: excerpts,
         allowed_document_ids: allowed_doc_ids,
         allowed_excerpt_ids: MapSet.new(Map.keys(excerpt_to_doc)),
         excerpt_to_document: excerpt_to_doc,
         confirmed_related_document_ids: confirmed_related_ids,
         retrieval_snapshot: snapshot
       }}
    end
  end

  @doc """
  Serializes an `EvidencePack` to a compact, JSON-encodable map passed to the
  explainer prompt. Contains only selected excerpts and structured facts, never
  unbounded archive data.
  """
  @spec to_prompt_payload(t()) :: map()
  def to_prompt_payload(%__MODULE__{} = pack) do
    %{
      "source_document" => %{
        "document_id" => pack.source_document.id,
        "filename" => pack.source_document.filename,
        "uploaded_at" => DateTime.to_iso8601(pack.source_document.inserted_at),
        "interpretation" => serialize_interpretation(pack.source_interpretation),
        "accounting_context" => pack.source_contextual_facts
      },
      "matters" =>
        Enum.map(pack.matters, fn entry ->
          %{
            "matter_id" => entry.matter.id,
            "title" => entry.matter.title,
            "kind" => entry.matter.kind,
            "status" => entry.matter.status,
            "link_state" => Atom.to_string(entry.link_state)
          }
        end),
      "relationships" =>
        Enum.map(pack.relationships, fn rel ->
          %{
            "relationship_id" => rel.id,
            "source_document_id" => rel.source_document_id,
            "target_document_id" => rel.target_document_id,
            "relationship_type" => rel.relationship_type,
            "status" => rel.status,
            "source" => rel.source,
            "rationale" => rel.rationale
          }
        end),
      "related_documents" =>
        Enum.map(pack.related_documents, fn rel_doc ->
          %{
            "document_id" => rel_doc.document.id,
            "filename" => rel_doc.document.filename,
            "retrieval_reasons" => rel_doc.reasons,
            "interpretation" => serialize_interpretation(rel_doc.interpretation),
            "accounting_context" => rel_doc.contextual_facts
          }
        end),
      "excerpts" =>
        Enum.map(pack.excerpts, fn ex ->
          %{
            "text_excerpt_id" => ex.text_excerpt_id,
            "document_id" => ex.document_id,
            "filename" => ex.filename,
            "page_number" => ex.page_number,
            "body" => ex.body
          }
        end)
    }
  end

  defp collect_candidates(scope, source_doc, source_interp, relationships, matters, max_docs) do
    # 1. Confirmed direct relationships + confirmed matter co-members
    confirmed_rel_ids =
      relationships
      |> Enum.filter(&(&1.status == "confirmed"))
      |> Enum.map(&other_doc_id(&1, source_doc.id))

    confirmed_matter_doc_ids =
      matters
      |> Enum.filter(&(&1.link_state == :confirmed))
      |> Enum.flat_map(&Matters.confirmed_document_ids_in_matter(scope, &1.matter.id))
      |> Enum.reject(&(&1 == source_doc.id))

    confirmed_ids = MapSet.new(confirmed_rel_ids ++ confirmed_matter_doc_ids)

    # 2. Exact normalized reference-number matches
    exact_ref_ids = exact_reference_candidate_ids(scope, source_doc.id, source_interp)

    # 3. Structured matches (same issuer/subject) + suggested relationships
    suggested_rel_ids =
      relationships
      |> Enum.filter(&(&1.status == "suggested"))
      |> Enum.map(&other_doc_id(&1, source_doc.id))

    structured_ids = structured_candidate_ids(scope, source_doc.id, source_interp)

    # 4. PostgreSQL FTS over scoped OCR text
    fts_ids = fts_candidate_ids(scope, source_doc.id, source_interp)

    ordered =
      merge_ranked_candidates(
        [
          {confirmed_rel_ids, "confirmed_relationship"},
          {confirmed_matter_doc_ids, "confirmed_matter"},
          {exact_ref_ids, "exact_reference"},
          {suggested_rel_ids, "suggested_relationship"},
          {structured_ids, "structured_match"},
          {fts_ids, "full_text_search"}
        ],
        source_doc.id,
        max_docs
      )

    {ordered, confirmed_ids}
  end

  defp other_doc_id(%{source_document_id: source_id, target_document_id: target_id}, source_id),
    do: target_id

  defp other_doc_id(%{source_document_id: source_id}, _doc_id), do: source_id

  defp merge_ranked_candidates(stages, source_doc_id, max_docs) do
    {order, reasons_by_id} =
      Enum.reduce(stages, {[], %{}}, fn {ids, reason}, acc ->
        Enum.reduce(ids, acc, &add_candidate_reason(&1, reason, source_doc_id, &2))
      end)

    order
    |> Enum.take(max_docs)
    |> Enum.map(fn id -> %{document_id: id, reasons: Map.fetch!(reasons_by_id, id)} end)
  end

  defp add_candidate_reason(id, _reason, source_doc_id, acc)
       when is_nil(id) or id == source_doc_id,
       do: acc

  defp add_candidate_reason(id, reason, _source_doc_id, {ord, map}) do
    ord = if Map.has_key?(map, id), do: ord, else: ord ++ [id]
    map = Map.update(map, id, [reason], fn existing -> Enum.uniq(existing ++ [reason]) end)
    {ord, map}
  end

  defp exact_reference_candidate_ids(_scope, _source_doc_id, nil), do: []

  defp exact_reference_candidate_ids(%Scope{user: %{id: user_id}}, source_doc_id, interp) do
    norms =
      (interp.reference_numbers || [])
      |> Enum.map(& &1.normalized)
      |> Enum.reject(&(&1 in [nil, ""]))
      |> MapSet.new()

    if MapSet.size(norms) == 0 do
      []
    else
      from(di in DocumentInterpretation,
        where:
          di.user_id == ^user_id and
            di.document_id != ^source_doc_id and
            di.status == "ready",
        order_by: [desc: di.inserted_at, desc: di.id],
        limit: 200
      )
      |> Repo.all()
      |> Enum.filter(fn di ->
        Enum.any?(di.reference_numbers || [], &MapSet.member?(norms, &1.normalized))
      end)
      |> Enum.map(& &1.document_id)
      |> Enum.uniq()
    end
  end

  defp structured_candidate_ids(_scope, _source_doc_id, nil), do: []

  defp structured_candidate_ids(%Scope{user: %{id: user_id}}, source_doc_id, interp) do
    issuer = interp.issuer && String.trim(interp.issuer)
    subject = interp.subject_label && String.trim(interp.subject_label)

    if issuer in [nil, ""] and subject in [nil, ""] do
      []
    else
      base =
        from(di in DocumentInterpretation,
          where:
            di.user_id == ^user_id and
              di.document_id != ^source_doc_id and
              di.status == "ready",
          order_by: [desc: di.inserted_at, desc: di.id],
          limit: 40,
          select: di.document_id
        )

      base
      |> filter_issuer_or_subject(issuer, subject)
      |> Repo.all()
      |> Enum.uniq()
    end
  end

  defp filter_issuer_or_subject(query, issuer, subject)
       when is_binary(issuer) and issuer != "" and is_binary(subject) and subject != "" do
    where(
      query,
      [di],
      fragment("lower(btrim(?)) = lower(btrim(?))", di.issuer, ^issuer) or
        fragment("lower(btrim(?)) = lower(btrim(?))", di.subject_label, ^subject)
    )
  end

  defp filter_issuer_or_subject(query, issuer, _subject)
       when is_binary(issuer) and issuer != "" do
    where(query, [di], fragment("lower(btrim(?)) = lower(btrim(?))", di.issuer, ^issuer))
  end

  defp filter_issuer_or_subject(query, _issuer, subject)
       when is_binary(subject) and subject != "" do
    where(query, [di], fragment("lower(btrim(?)) = lower(btrim(?))", di.subject_label, ^subject))
  end

  defp fts_candidate_ids(_scope, _source_doc_id, nil), do: []

  defp fts_candidate_ids(scope, source_doc_id, interp) do
    terms =
      [
        interp.issuer,
        interp.subject_label
        | Enum.map(interp.reference_numbers || [], & &1.value)
      ]
      |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
      |> Enum.uniq()
      |> Enum.take(5)

    case terms do
      [] ->
        []

      list ->
        query = Enum.join(list, " OR ")

        scope
        |> DocumentEvidence.search_texts(query, exclude_document_id: source_doc_id, limit: 10)
        |> Enum.map(& &1.document_id)
    end
  end

  defp load_related_documents(_scope, []), do: []

  defp load_related_documents(%Scope{user: %{id: user_id}} = scope, candidate_entries) do
    ids = Enum.map(candidate_entries, & &1.document_id)

    docs_by_id =
      from(d in Document, where: d.user_id == ^user_id and d.id in ^ids)
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    Enum.flat_map(candidate_entries, fn %{document_id: id, reasons: reasons} ->
      case Map.get(docs_by_id, id) do
        %Document{} = doc ->
          %{effective: interp} = DocumentIntelligence.get_effective_interpretation(scope, doc.id)

          [
            %{
              document: doc,
              reasons: reasons,
              text: DocumentEvidence.get_latest_text(scope, doc.id),
              interpretation: interp,
              contextual_facts: DuplicateSeeds.contextual_facts(scope, doc.id)
            }
          ]

        nil ->
          []
      end
    end)
  end

  defp select_excerpts(source_doc, source_text, related_docs, max_excerpts, max_bytes, max_tokens) do
    source_candidates =
      excerpts_for_doc(source_doc, source_text, @source_excerpt_limit)

    related_candidates =
      Enum.flat_map(related_docs, fn rel ->
        excerpts_for_doc(rel.document, rel.text, @related_excerpt_limit)
      end)

    Enum.reduce_while(
      source_candidates ++ related_candidates,
      {[], %{count: 0, bytes: 0, tokens: 0}},
      fn ex, {acc, stats} ->
        next_bytes = stats.bytes + byte_size(ex.body)
        next_tokens = stats.tokens + ex.token_estimate
        next_count = stats.count + 1

        if next_count <= max_excerpts and next_bytes <= max_bytes and next_tokens <= max_tokens do
          {:cont, {[ex | acc], %{count: next_count, bytes: next_bytes, tokens: next_tokens}}}
        else
          {:halt, {acc, stats}}
        end
      end
    )
    |> then(fn {rev, stats} -> {Enum.reverse(rev), stats} end)
  end

  defp excerpts_for_doc(_doc, nil, _limit), do: []

  defp excerpts_for_doc(doc, %DocumentText{excerpts: excerpts}, limit) do
    excerpts
    |> Enum.take(limit)
    |> Enum.map(fn ex ->
      %{
        text_excerpt_id: ex.id,
        document_id: doc.id,
        filename: doc.filename,
        page_number: ex.page_number,
        position: ex.position,
        body: ex.body,
        token_estimate: ex.token_estimate
      }
    end)
  end

  defp serialize_interpretation(nil), do: nil

  defp serialize_interpretation(%DocumentInterpretation{} = interp) do
    %{
      "source" => interp.source,
      "document_role" => interp.document_role,
      "document_date" => interp.document_date && Date.to_iso8601(interp.document_date),
      "issuer" => interp.issuer,
      "subject_label" => interp.subject_label,
      "reference_numbers" =>
        Enum.map(interp.reference_numbers || [], fn r ->
          %{"kind" => r.kind, "value" => r.value, "normalized" => r.normalized}
        end),
      "periods" =>
        Enum.map(interp.periods || [], fn p ->
          %{
            "kind" => p.kind,
            "start_date" => p.start_date && Date.to_iso8601(p.start_date),
            "end_date" => p.end_date && Date.to_iso8601(p.end_date),
            "label" => p.label
          }
        end),
      "obligations" =>
        Enum.map(interp.obligations || [], fn o ->
          %{
            "amount_cents" => o.amount_cents,
            "currency" => o.currency,
            "due_date" => o.due_date && Date.to_iso8601(o.due_date),
            "reference" => o.reference
          }
        end)
    }
  end
end
