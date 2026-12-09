defmodule ZaimuTomo.DocumentIntelligence.Relationships do
  @moduledoc """
  Conservative candidate relationship and matter-membership suggestion
  generator.

  Produces `source: "machine", status: "suggested"` relationships and
  `link_source: "system_suggestion"` matter links backed by explicit
  content-derived evidence metadata and rationale. User-rejected suggestions
  are never resurrected on re-OCR or reverse direction (`B -> A`).

  Signal order:

    1. Duplicate candidates seeded from `Accounting.duplicate_check/3`
       (excluding `source_file_reuse_confirmed` entries).
    2. Exact normalized reference-number matches across the user's archive
       (indexed SQL JSONB lookup, no 100-row scan cap).
    3. Issuer + subject_label + period compatibility (never conflating distinct
       tax/service periods into `same_obligation_as` or `duplicate_of`).
    4. Open financial-matter suggestions by exact reference on a confirmed
       member or normalized matter issuer (+ compatible subject).
  """

  import Ecto.Query, warn: false

  alias ZaimuTomo.Accounting
  alias ZaimuTomo.Accounting.JournalEntry
  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentEvidence
  alias ZaimuTomo.DocumentIntelligence
  alias ZaimuTomo.DocumentIntelligence.DocumentInterpretation
  alias ZaimuTomo.DocumentProcessing.ExtractedContent.ExtractedContent
  alias ZaimuTomo.DocumentProcessing.ExtractedData
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Matters
  alias ZaimuTomo.Matters.FinancialMatter
  alias ZaimuTomo.Matters.MatterDocument
  alias ZaimuTomo.Repo
  alias ZaimuTomo.Review.ReviewDecision

  @doc """
  Refreshes machine relationship and matter suggestions for `document_id`
  within `scope.user`. Returns `{:ok, created_relationships}`.
  """
  @spec refresh_suggestions(Scope.t(), integer()) :: {:ok, [map()]}
  def refresh_suggestions(%Scope{} = scope, document_id) when is_integer(document_id) do
    source_excerpt_ids = top_excerpt_ids(scope, document_id)

    duplicate_suggestions =
      seed_duplicate_suggestions(scope, document_id, source_excerpt_ids)

    %{effective: source_interp} =
      DocumentIntelligence.get_effective_interpretation(scope, document_id)

    interpretation_suggestions =
      if source_interp do
        _ = suggest_matters_for_document(scope, document_id, source_interp)
        suggest_from_interpretation(scope, document_id, source_interp, source_excerpt_ids)
      else
        []
      end

    {:ok, duplicate_suggestions ++ interpretation_suggestions}
  end

  # ---------------------------------------------------------------------------
  # 1. Duplicate candidates from Accounting.duplicate_check/3
  # ---------------------------------------------------------------------------

  defp seed_duplicate_suggestions(scope, document_id, source_excerpt_ids) do
    scope
    |> duplicate_candidates_for_document(document_id)
    |> Enum.flat_map(fn candidate ->
      target_excerpt_ids = top_excerpt_ids(scope, candidate.target_document_id)

      attrs = %{
        source_document_id: document_id,
        target_document_id: candidate.target_document_id,
        relationship_type: "duplicate_of",
        confidence: duplicate_confidence(candidate.reason),
        rationale: duplicate_rationale(candidate.reason),
        evidence: %{
          "signal" => "accounting_duplicate_check:#{candidate.reason}",
          "matched_value" => candidate.matched_value,
          "source_excerpt_ids" => source_excerpt_ids,
          "target_excerpt_ids" => target_excerpt_ids
        }
      }

      case Matters.suggest_relationship(scope, attrs) do
        {:ok, rel} -> [rel]
        _ -> []
      end
    end)
  end

  defp duplicate_candidates_for_document(%Scope{user: %{id: user_id}}, document_id) do
    with %Document{} = document <- Repo.get_by(Document, id: document_id, user_id: user_id),
         %ExtractedContent{status: "success"} = ec <-
           latest_extracted_content(document_id, user_id),
         %ExtractedData{} = data <- effective_extracted_data(ec),
         false <- reuse_confirmed_for_extraction?(ec) do
      %{verdict: verdict, candidates: candidates} =
        Accounting.duplicate_check(user_id, data, document.content_sha256)

      if verdict == :none do
        []
      else
        resolve_duplicate_targets(candidates, document, data, user_id)
      end
    else
      _ -> []
    end
  end

  defp latest_extracted_content(document_id, user_id) do
    from(ec in ExtractedContent,
      where: ec.document_id == ^document_id and ec.user_id == ^user_id,
      order_by: [desc: ec.inserted_at, desc: ec.id],
      limit: 1,
      preload: [review_decision: :journal_entry]
    )
    |> Repo.one()
  end

  defp effective_extracted_data(%ExtractedContent{review_decision: %ReviewDecision{} = rd}),
    do: ReviewDecision.effective_data(rd)

  defp effective_extracted_data(%ExtractedContent{extracted_data: %ExtractedData{} = data}),
    do: data

  defp effective_extracted_data(_ec), do: nil

  defp reuse_confirmed_for_extraction?(%ExtractedContent{
         review_decision: %ReviewDecision{
           journal_entry: %JournalEntry{source_file_reuse_confirmed: true}
         }
       }),
       do: true

  defp reuse_confirmed_for_extraction?(_ec), do: false

  defp resolve_duplicate_targets(candidates, %Document{} = document, %ExtractedData{} = data, uid) do
    entries =
      candidates
      |> Enum.reject(fn %{entry: entry} -> entry.source_file_reuse_confirmed end)
      |> Enum.map(fn %{entry: entry, reason: reason} ->
        {reason, entry.review_decision_id, duplicate_matched_value(reason, document, data)}
      end)

    resolve_duplicate_entries(entries, document.id, uid)
  end

  defp resolve_duplicate_entries([], _source_doc_id, _uid), do: []

  defp resolve_duplicate_entries(entries, source_doc_id, uid) do
    rd_ids = entries |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    doc_by_rd =
      from(rd in ReviewDecision,
        join: ec in ExtractedContent,
        on: ec.id == rd.extracted_content_id,
        where: rd.id in ^rd_ids and ec.user_id == ^uid,
        select: {rd.id, ec.document_id}
      )
      |> Repo.all()
      |> Map.new()

    entries
    |> Enum.flat_map(&build_duplicate_candidate(&1, doc_by_rd, source_doc_id))
    |> Enum.uniq_by(& &1.target_document_id)
  end

  defp build_duplicate_candidate({reason, rd_id, matched_value}, doc_by_rd, source_doc_id) do
    case Map.get(doc_by_rd, rd_id) do
      target_doc_id when is_integer(target_doc_id) and target_doc_id != source_doc_id ->
        [%{target_document_id: target_doc_id, reason: reason, matched_value: matched_value}]

      _ ->
        []
    end
  end

  defp duplicate_matched_value(:same_file, %Document{content_sha256: sha}, _data),
    do: sha || "same_file"

  defp duplicate_matched_value(:invoice_number, _doc, %ExtractedData{} = data) do
    issuer = normalize_text(data.issuer) || ""
    inv_no = DocumentInterpretation.normalize_reference(data.invoice_number || "")
    "#{issuer}:#{inv_no}"
  end

  defp duplicate_matched_value(:same_details, _doc, %ExtractedData{} = data) do
    issuer = normalize_text(data.issuer) || ""
    "#{issuer}:#{data.invoice_date}:#{data.currency}:#{data.amount_to_pay_cents}"
  end

  defp duplicate_confidence(:same_file), do: 0.95
  defp duplicate_confidence(:invoice_number), do: 0.9
  defp duplicate_confidence(:same_details), do: 0.75

  defp duplicate_rationale(:same_file),
    do: "Matches a posted entry created from the same uploaded file (duplicate check)."

  defp duplicate_rationale(:invoice_number),
    do: "Shares the same issuer and invoice number as a posted entry (duplicate check)."

  defp duplicate_rationale(:same_details),
    do: "Matches issuer, date, amount, and currency of a posted entry (duplicate check)."

  # ---------------------------------------------------------------------------
  # 2 & 3. Indexed SQL reference-number and issuer/period suggestions
  # ---------------------------------------------------------------------------

  defp suggest_from_interpretation(scope, document_id, source_interp, source_excerpt_ids) do
    source_refs = normalized_refs(source_interp)
    norm_issuer = normalize_text(source_interp.issuer)

    ref_peers =
      scope
      |> query_peer_doc_ids_by_refs(document_id, MapSet.to_list(source_refs))
      |> load_effective_peers(scope)

    issuer_peers =
      scope
      |> query_peer_doc_ids_by_issuer(document_id, norm_issuer)
      |> load_effective_peers(scope)

    ref_suggestions =
      suggest_by_exact_references(
        scope,
        document_id,
        source_interp,
        source_refs,
        ref_peers,
        source_excerpt_ids
      )

    structured_suggestions =
      suggest_by_structured_compatibility(
        scope,
        document_id,
        source_interp,
        issuer_peers,
        source_excerpt_ids
      )

    ref_suggestions ++ structured_suggestions
  end

  defp query_peer_doc_ids_by_refs(_scope, _document_id, []), do: []

  defp query_peer_doc_ids_by_refs(%Scope{user: %{id: user_id}}, document_id, norm_refs) do
    from(di in DocumentInterpretation,
      where:
        di.user_id == ^user_id and
          di.document_id != ^document_id and
          di.status == "ready" and
          fragment(
            "EXISTS (SELECT 1 FROM jsonb_array_elements(?) AS ref WHERE ref ->> 'normalized' = ANY(?))",
            di.reference_numbers,
            ^norm_refs
          ),
      distinct: di.document_id,
      select: di.document_id
    )
    |> Repo.all()
  end

  defp query_peer_doc_ids_by_issuer(_scope, _document_id, nil), do: []

  defp query_peer_doc_ids_by_issuer(%Scope{user: %{id: user_id}}, document_id, norm_issuer) do
    from(di in DocumentInterpretation,
      where:
        di.user_id == ^user_id and
          di.document_id != ^document_id and
          di.status == "ready" and
          fragment("lower(btrim(?)) = ?", di.issuer, ^norm_issuer),
      distinct: di.document_id,
      select: di.document_id
    )
    |> Repo.all()
  end

  defp load_effective_peers(doc_ids, scope) do
    Enum.flat_map(doc_ids, fn peer_id ->
      case DocumentIntelligence.get_effective_interpretation(scope, peer_id) do
        %{effective: %DocumentInterpretation{} = interp} -> [{peer_id, interp}]
        _ -> []
      end
    end)
  end

  defp suggest_by_exact_references(
         scope,
         document_id,
         source_interp,
         source_refs,
         peers,
         source_excerpt_ids
       ) do
    if MapSet.size(source_refs) == 0 do
      []
    else
      ctx = %{
        scope: scope,
        document_id: document_id,
        source_interp: source_interp,
        source_refs: source_refs,
        source_excerpt_ids: source_excerpt_ids
      }

      Enum.flat_map(peers, &suggest_peer_by_ref(ctx, &1))
    end
  end

  defp suggest_peer_by_ref(ctx, {peer_id, peer_interp}) do
    case ctx.source_refs |> MapSet.intersection(normalized_refs(peer_interp)) |> Enum.sort() do
      [] ->
        []

      [first_ref | _] ->
        rel_type = infer_relationship_type(ctx.source_interp, peer_interp, :exact_reference)
        target_excerpt_ids = top_excerpt_ids(ctx.scope, peer_id)

        insert_suggested_relationship(ctx.scope, %{
          source_document_id: ctx.document_id,
          target_document_id: peer_id,
          relationship_type: rel_type,
          confidence: 0.9,
          rationale: "Shares normalized reference #{first_ref}.",
          evidence: %{
            "signal" => "exact_reference",
            "matched_value" => first_ref,
            "source_excerpt_ids" => ctx.source_excerpt_ids,
            "target_excerpt_ids" => target_excerpt_ids
          }
        })
    end
  end

  defp suggest_by_structured_compatibility(
         scope,
         document_id,
         source_interp,
         peers,
         source_excerpt_ids
       ) do
    ctx = %{
      scope: scope,
      document_id: document_id,
      source_interp: source_interp,
      source_excerpt_ids: source_excerpt_ids
    }

    Enum.flat_map(peers, &suggest_peer_by_period(ctx, &1))
  end

  defp suggest_peer_by_period(ctx, {peer_id, peer_interp}) do
    if compatible_issuer_subject_period?(ctx.source_interp, peer_interp) do
      rel_type = infer_relationship_type(ctx.source_interp, peer_interp, :same_period)
      target_excerpt_ids = top_excerpt_ids(ctx.scope, peer_id)

      period_key =
        ctx.source_interp.periods
        |> Enum.map(&normalize_text(&1.label))
        |> Enum.reject(&is_nil/1)
        |> Enum.sort()
        |> Enum.join(",")

      insert_suggested_relationship(ctx.scope, %{
        source_document_id: ctx.document_id,
        target_document_id: peer_id,
        relationship_type: rel_type,
        confidence: 0.72,
        rationale:
          "Same issuer (#{ctx.source_interp.issuer}) and compatible period/subject for #{ctx.source_interp.document_role} -> #{peer_interp.document_role}.",
        evidence: %{
          "signal" => "issuer_subject_period",
          "matched_value" => "#{normalize_text(ctx.source_interp.issuer)}:#{period_key}",
          "source_excerpt_ids" => ctx.source_excerpt_ids,
          "target_excerpt_ids" => target_excerpt_ids
        }
      })
    else
      []
    end
  end

  defp insert_suggested_relationship(scope, attrs) do
    case Matters.suggest_relationship(scope, attrs) do
      {:ok, rel} -> [rel]
      _ -> []
    end
  end

  # ---------------------------------------------------------------------------
  # 4. Conservative open-matter membership suggestions
  # ---------------------------------------------------------------------------

  @doc """
  Suggests open financial matters owned by `scope.user` for `document_id` based
  on its effective interpretation (`exact_reference` with a confirmed member or
  normalized `matter.issuer` + compatible `subject_label`). Never resurfaces a
  matter link the user already confirmed or rejected.
  """
  @spec suggest_matters_for_document(Scope.t(), integer(), DocumentInterpretation.t()) ::
          [MatterDocument.t()]
  def suggest_matters_for_document(
        %Scope{user: %{id: user_id}} = scope,
        document_id,
        %DocumentInterpretation{} = source_interp
      ) do
    decided_matter_ids =
      from(md in MatterDocument,
        where: md.user_id == ^user_id and md.document_id == ^document_id,
        select: md.matter_id
      )
      |> Repo.all()
      |> MapSet.new()

    open_matters =
      from(m in FinancialMatter,
        where: m.user_id == ^user_id and m.status == "open"
      )
      |> Repo.all()
      |> Enum.reject(&MapSet.member?(decided_matter_ids, &1.id))

    source_refs = normalized_refs(source_interp)
    norm_issuer = normalize_text(source_interp.issuer)

    ref_matched_doc_ids =
      scope
      |> query_peer_doc_ids_by_refs(document_id, MapSet.to_list(source_refs))
      |> MapSet.new()

    ctx = %{
      scope: scope,
      document_id: document_id,
      source_interp: source_interp,
      norm_issuer: norm_issuer,
      ref_matched_doc_ids: ref_matched_doc_ids
    }

    Enum.flat_map(open_matters, &maybe_suggest_open_matter(ctx, &1))
  end

  defp maybe_suggest_open_matter(ctx, matter) do
    case match_open_matter(
           ctx.scope,
           matter,
           ctx.source_interp,
           ctx.norm_issuer,
           ctx.ref_matched_doc_ids
         ) do
      nil ->
        []

      {confidence, rationale} ->
        insert_suggested_matter_link(ctx, matter.id, confidence, rationale)
    end
  end

  defp insert_suggested_matter_link(ctx, matter_id, confidence, rationale) do
    case Matters.suggest_matter_document(ctx.scope, matter_id, ctx.document_id, %{
           role: ctx.source_interp.document_role,
           confidence: confidence,
           rationale: rationale
         }) do
      {:ok, link} -> [link]
      _ -> []
    end
  end

  defp match_open_matter(scope, %FinancialMatter{} = matter, source_interp, norm_issuer, ref_docs) do
    member_ids = Matters.confirmed_document_ids_in_matter(scope, matter.id)

    cond do
      Enum.any?(member_ids, &MapSet.member?(ref_docs, &1)) ->
        {0.9, "Shares a reference number with a confirmed document in #{matter.title}."}

      not is_nil(norm_issuer) and
        normalize_text(matter.issuer) == norm_issuer and
          subjects_compatible?(source_interp.subject_label, matter.subject_label) ->
        {0.8, "Matches issuer #{matter.issuer} on open matter #{matter.title}."}

      true ->
        nil
    end
  end

  # ---------------------------------------------------------------------------
  # Compatibility predicates
  # ---------------------------------------------------------------------------

  defp compatible_issuer_subject_period?(source, peer) do
    same_issuer? =
      not is_nil(normalize_text(source.issuer)) and
        normalize_text(source.issuer) == normalize_text(peer.issuer)

    same_issuer? and
      subjects_compatible?(source.subject_label, peer.subject_label) and
      periods_overlap?(source.periods, peer.periods) and
      relatable_role_pair?(source.document_role, peer.document_role)
  end

  defp subjects_compatible?(nil, _), do: true
  defp subjects_compatible?(_, nil), do: true
  defp subjects_compatible?(a, b), do: normalize_text(a) == normalize_text(b)

  defp periods_overlap?([], _), do: false
  defp periods_overlap?(_, []), do: false

  defp periods_overlap?(periods_a, periods_b) do
    Enum.any?(periods_a, fn pa ->
      Enum.any?(periods_b, &period_matches?(pa, &1))
    end)
  end

  defp period_matches?(%{start_date: %Date{} = s1, end_date: %Date{} = e1}, %{
         start_date: %Date{} = s2,
         end_date: %Date{} = e2
       }) do
    Date.compare(s1, e2) != :gt and Date.compare(s2, e1) != :gt
  end

  defp period_matches?(%{label: l1}, %{label: l2})
       when is_binary(l1) and is_binary(l2) do
    normalize_text(l1) == normalize_text(l2)
  end

  defp period_matches?(_, _), do: false

  defp relatable_role_pair?(source_role, peer_role) do
    {source_role, peer_role} in [
      {"reminder", "invoice"},
      {"reminder", "provisional_tax_bill"},
      {"reminder", "tax_assessment"},
      {"credit_note", "invoice"},
      {"payment_confirmation", "invoice"},
      {"payment_confirmation", "provisional_tax_bill"},
      {"payment_confirmation", "tax_assessment"},
      {"reconciliation", "provisional_tax_bill"},
      {"tax_assessment", "provisional_tax_bill"}
    ]
  end

  defp infer_relationship_type(%{document_role: "credit_note"}, _peer, _signal), do: "corrects"

  defp infer_relationship_type(%{document_role: "payment_confirmation"}, _peer, _signal),
    do: "payment_for"

  defp infer_relationship_type(%{document_role: "reminder"}, _peer, _signal),
    do: "same_obligation_as"

  defp infer_relationship_type(
         %{document_role: role},
         %{document_role: "provisional_tax_bill"},
         :same_period
       )
       when role in ["reconciliation", "tax_assessment"],
       do: "settles"

  defp infer_relationship_type(_source, _peer, _signal), do: "references"

  defp normalized_refs(%{reference_numbers: refs}) when is_list(refs) do
    refs
    |> Enum.map(& &1.normalized)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> MapSet.new()
  end

  defp normalized_refs(_), do: MapSet.new()

  defp top_excerpt_ids(scope, document_id) do
    scope
    |> DocumentEvidence.list_excerpts(document_id)
    |> Enum.take(3)
    |> Enum.map(& &1.id)
  end

  defp normalize_text(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> nil
      norm -> norm
    end
  end

  defp normalize_text(_), do: nil
end
