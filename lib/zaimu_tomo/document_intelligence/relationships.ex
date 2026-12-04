defmodule ZaimuTomo.DocumentIntelligence.Relationships do
  @moduledoc """
  Conservative candidate relationship generator.

  Produces `source: "machine", status: "suggested"` relationships only, backed
  by explicit evidence metadata and rationale. User-rejected suggestions are
  never resurrected unless genuinely new evidence appears.

  Signal order:

    1. Duplicate candidates seeded from `Accounting.duplicate_check/3`
       (excluding `source_file_reuse_confirmed` entries).
    2. Exact normalized reference-number matches across the user's effective
       interpretations.
    3. Issuer + subject_label + period compatibility (never conflating distinct
       tax/service periods into `same_obligation_as` or `duplicate_of`).
  """

  import Ecto.Query, warn: false

  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentEvidence
  alias ZaimuTomo.DocumentIntelligence
  alias ZaimuTomo.DocumentIntelligence.DocumentInterpretation
  alias ZaimuTomo.DocumentIntelligence.DuplicateSeeds
  alias ZaimuTomo.Matters
  alias ZaimuTomo.Repo

  @doc """
  Refreshes machine relationship suggestions for `document_id` within
  `scope.user`. Returns `{:ok, created_relationships}`.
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
        suggest_from_interpretation(scope, document_id, source_interp, source_excerpt_ids)
      else
        []
      end

    {:ok, duplicate_suggestions ++ interpretation_suggestions}
  end

  defp seed_duplicate_suggestions(scope, document_id, source_excerpt_ids) do
    scope
    |> DuplicateSeeds.candidates_for_document(document_id)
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
          "matched_value" => to_string(candidate.journal_entry_id),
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

  defp duplicate_confidence(:same_file), do: 0.95
  defp duplicate_confidence(:invoice_number), do: 0.9
  defp duplicate_confidence(:same_details), do: 0.75

  defp duplicate_rationale(:same_file),
    do: "Matches a posted entry created from the same uploaded file (duplicate check)."

  defp duplicate_rationale(:invoice_number),
    do: "Shares the same issuer and invoice number as a posted entry (duplicate check)."

  defp duplicate_rationale(:same_details),
    do: "Matches issuer, date, amount, and currency of a posted entry (duplicate check)."

  defp suggest_from_interpretation(scope, document_id, source_interp, source_excerpt_ids) do
    peers = load_peer_effective_interpretations(scope, document_id)

    ref_suggestions =
      suggest_by_exact_references(scope, document_id, source_interp, peers, source_excerpt_ids)

    structured_suggestions =
      suggest_by_structured_compatibility(
        scope,
        document_id,
        source_interp,
        peers,
        source_excerpt_ids
      )

    ref_suggestions ++ structured_suggestions
  end

  defp load_peer_effective_interpretations(%Scope{user: %{id: user_id}} = scope, document_id) do
    peer_doc_ids =
      from(di in DocumentInterpretation,
        where:
          di.user_id == ^user_id and
            di.document_id != ^document_id and
            di.status == "ready",
        distinct: di.document_id,
        select: di.document_id,
        limit: 100
      )
      |> Repo.all()

    Enum.flat_map(peer_doc_ids, fn peer_id ->
      case DocumentIntelligence.get_effective_interpretation(scope, peer_id) do
        %{effective: %DocumentInterpretation{} = interp} -> [{peer_id, interp}]
        _ -> []
      end
    end)
  end

  defp suggest_by_exact_references(scope, document_id, source_interp, peers, source_excerpt_ids) do
    source_refs = normalized_refs(source_interp)

    if MapSet.size(source_refs) == 0 do
      []
    else
      Enum.flat_map(
        peers,
        &suggest_peer_by_reference(
          scope,
          document_id,
          source_interp,
          source_refs,
          source_excerpt_ids,
          &1
        )
      )
    end
  end

  defp suggest_peer_by_reference(
         scope,
         document_id,
         source_interp,
         source_refs,
         source_excerpt_ids,
         {peer_id, peer_interp}
       ) do
    case source_refs |> MapSet.intersection(normalized_refs(peer_interp)) |> MapSet.to_list() do
      [] ->
        []

      [first_ref | _] ->
        rel_type = infer_relationship_type(source_interp, peer_interp, :exact_reference)
        target_excerpt_ids = top_excerpt_ids(scope, peer_id)

        maybe_suggest(scope, %{
          source_document_id: document_id,
          target_document_id: peer_id,
          relationship_type: rel_type,
          confidence: 0.85,
          rationale: "Shares exact normalized reference #{first_ref}.",
          evidence: %{
            "signal" => "exact_reference",
            "matched_value" => first_ref,
            "source_excerpt_ids" => source_excerpt_ids,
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
    case normalize_text(source_interp.issuer) do
      nil ->
        []

      source_issuer ->
        Enum.flat_map(
          peers,
          &suggest_peer_by_structure(
            scope,
            document_id,
            source_interp,
            source_issuer,
            source_excerpt_ids,
            &1
          )
        )
    end
  end

  defp suggest_peer_by_structure(
         scope,
         document_id,
         source_interp,
         source_issuer,
         source_excerpt_ids,
         {peer_id, peer_interp}
       ) do
    if compatible_same_period_pair?(source_interp, peer_interp, source_issuer) do
      rel_type = infer_relationship_type(source_interp, peer_interp, :same_period)
      target_excerpt_ids = top_excerpt_ids(scope, peer_id)

      maybe_suggest(scope, %{
        source_document_id: document_id,
        target_document_id: peer_id,
        relationship_type: rel_type,
        confidence: 0.65,
        rationale:
          "Same issuer (#{source_interp.issuer}) and overlapping period for related roles.",
        evidence: %{
          "signal" => "issuer_period_match",
          "matched_value" => source_issuer,
          "source_excerpt_ids" => source_excerpt_ids,
          "target_excerpt_ids" => target_excerpt_ids
        }
      })
    else
      []
    end
  end

  defp maybe_suggest(scope, attrs) do
    case Matters.suggest_relationship(scope, attrs) do
      {:ok, rel} -> [rel]
      _ -> []
    end
  end

  # Only relate documents structurally when they share the same issuer, compatible
  # subject (when both specify one), AND an overlapping period. Distinct years
  # (e.g. 2025 reconciliation vs 2026 provisional tax bill) must NOT be suggested
  # as same_obligation_as or supersedes.
  defp compatible_same_period_pair?(source, peer, source_issuer) do
    normalize_text(peer.issuer) == source_issuer and
      subjects_compatible?(source.subject_label, peer.subject_label) and
      periods_overlap?(source.periods || [], peer.periods || []) and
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
