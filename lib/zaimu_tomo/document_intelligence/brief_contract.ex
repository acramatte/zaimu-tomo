defmodule ZaimuTomo.DocumentIntelligence.BriefContract do
  @moduledoc """
  Deterministic validator for `:explainer` LLM output before a `DocumentBrief`
  can be persisted as `ready`.

  Enforces:

    1. Non-empty `evidence` and `summary_citation_excerpt_ids` citing at least
       one excerpt from the source document (when source excerpts exist in the
       pack) — an uncited summary can never be saved `ready`.
    2. Every citation in `evidence` references a `(document_id, text_excerpt_id)`
       pair actually present in the current user's `EvidencePack`.
    3. Every material claim (summary, every period, every current obligation,
       and every relationship explanation) carries at least one valid citation
       listed in `evidence`.
    4. A relationship explanation may claim `support_level: "confirmed"` ONLY
       when that exact `(related_document_id, relationship_type)` pair is a
       user-confirmed `DocumentRelationship` in `pack.confirmed_relationships`
       (mere matter co-membership never validates `confirmed` on an arbitrary
       relationship type).
    5. When a document has no usable source OCR excerpts (`pack.excerpts == []`),
       `insufficient_evidence_brief/1` produces the canonical fallback message
       directly without calling the LLM.
  """

  alias ZaimuTomo.DocumentIntelligence.DocumentInterpretation
  alias ZaimuTomo.DocumentIntelligence.EvidencePack
  alias ZaimuTomo.Matters.DocumentRelationship

  @roles DocumentInterpretation.document_roles()
  @relationship_types DocumentRelationship.relationship_types()
  @support_levels ~w(confirmed inferred)
  @insufficient_evidence_message "I could not determine this from the uploaded document"

  @doc "Canonical message shown when a document lacks usable source evidence."
  @spec insufficient_evidence_message() :: String.t()
  def insufficient_evidence_message, do: @insufficient_evidence_message

  @doc """
  Builds a safe, schema-valid brief when no source OCR excerpts exist.
  """
  @spec insufficient_evidence_brief(EvidencePack.t()) :: map()
  def insufficient_evidence_brief(%EvidencePack{} = pack) do
    role =
      case pack.source_interpretation do
        %{document_role: r} when is_binary(r) and r in @roles -> r
        _ -> "other"
      end

    %{
      "summary" => @insufficient_evidence_message,
      "summary_citation_excerpt_ids" => [],
      "current_document_role" => role,
      "subject_label" => pack.source_interpretation && pack.source_interpretation.subject_label,
      "issuer" => pack.source_interpretation && pack.source_interpretation.issuer,
      "periods" => [],
      "current_obligations" => [],
      "relationship_explanations" => [],
      "unknowns" => [
        "No readable OCR text excerpts are available for this document."
      ],
      "evidence" => []
    }
  end

  @doc """
  Validates a raw candidate map (string or atom keys) from the explainer LLM
  against the scoped `EvidencePack`.

  Returns `{:ok, normalized_map}` with string keys ready for JSONB persistence,
  or `{:error, {:invalid_brief, reasons}}`.
  """
  @spec validate(map() | term(), EvidencePack.t()) ::
          {:ok, map()} | {:error, {:invalid_brief, [String.t()]}}
  def validate(candidate, %EvidencePack{} = pack) when is_map(candidate) do
    raw = stringify_top_keys(candidate)
    excerpt_to_doc = pack.excerpt_to_document

    with {:ok, summary} <- validate_non_empty_string(raw["summary"], "summary"),
         {:ok, role} <- validate_role(raw["current_document_role"]),
         {:ok, evidence} <- validate_evidence(raw["evidence"], excerpt_to_doc),
         cited_excerpt_ids = MapSet.new(evidence, & &1["text_excerpt_id"]),
         {:ok, summary_citation_ids} <-
           validate_summary_citations(
             raw["summary_citation_excerpt_ids"],
             cited_excerpt_ids,
             excerpt_to_doc,
             pack.source_document.id
           ),
         {:ok, periods} <- validate_periods(raw["periods"], cited_excerpt_ids, excerpt_to_doc),
         {:ok, obligations} <-
           validate_obligations(raw["current_obligations"], cited_excerpt_ids, excerpt_to_doc),
         {:ok, relationships} <-
           validate_relationships(
             raw["relationship_explanations"],
             cited_excerpt_ids,
             excerpt_to_doc,
             pack
           ),
         {:ok, unknowns} <- validate_unknowns(raw["unknowns"]) do
      {:ok,
       %{
         "summary" => summary,
         "summary_citation_excerpt_ids" => summary_citation_ids,
         "current_document_role" => role,
         "subject_label" => normalize_optional_string(raw["subject_label"]),
         "issuer" => normalize_optional_string(raw["issuer"]),
         "periods" => periods,
         "current_obligations" => obligations,
         "relationship_explanations" => relationships,
         "unknowns" => unknowns,
         "evidence" => evidence
       }}
    end
  end

  def validate(_other, _pack), do: {:error, {:invalid_brief, ["brief payload must be a map"]}}

  defp validate_non_empty_string(value, field) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, {:invalid_brief, ["#{field} must not be blank"]}}
      trimmed -> {:ok, trimmed}
    end
  end

  defp validate_non_empty_string(_value, field),
    do: {:error, {:invalid_brief, ["#{field} must be a non-empty string"]}}

  defp validate_role(role) when is_binary(role) and role in @roles, do: {:ok, role}

  defp validate_role(role),
    do: {:error, {:invalid_brief, ["invalid current_document_role: #{inspect(role)}"]}}

  defp validate_evidence([], _excerpt_to_doc),
    do: {:error, {:invalid_brief, ["evidence must include at least one source citation"]}}

  defp validate_evidence(list, excerpt_to_doc) when is_list(list) do
    list
    |> Enum.with_index(1)
    |> Enum.map(fn {item, idx} -> validate_citation(item, idx, excerpt_to_doc) end)
    |> collect_results()
  end

  defp validate_evidence(_other, _excerpt_to_doc),
    do: {:error, {:invalid_brief, ["evidence must be a non-empty list"]}}

  defp validate_citation(item, idx, excerpt_to_doc) when is_map(item) do
    raw = stringify_top_keys(item)
    doc_id = parse_int(raw["document_id"])
    excerpt_id = parse_int(raw["text_excerpt_id"])
    claim = normalize_optional_string(raw["claim"])
    support_level = raw["support_level"]

    cond do
      is_nil(doc_id) or is_nil(excerpt_id) ->
        {:error, "evidence[#{idx}] must include integer document_id and text_excerpt_id"}

      Map.get(excerpt_to_doc, excerpt_id) != doc_id ->
        {:error,
         "evidence[#{idx}] cites excerpt #{excerpt_id} for document #{doc_id}, which is not in the scoped evidence pack"}

      is_nil(claim) ->
        {:error, "evidence[#{idx}] must include a non-empty claim"}

      support_level not in @support_levels ->
        {:error, "evidence[#{idx}] support_level must be confirmed or inferred"}

      true ->
        {:ok,
         %{
           "document_id" => doc_id,
           "text_excerpt_id" => excerpt_id,
           "claim" => claim,
           "support_level" => support_level
         }}
    end
  end

  defp validate_citation(_item, idx, _excerpt_to_doc),
    do: {:error, "evidence[#{idx}] must be an object"}

  defp validate_summary_citations(raw_ids, cited_excerpt_ids, excerpt_to_doc, source_doc_id) do
    case validate_claim_citations(raw_ids, cited_excerpt_ids, excerpt_to_doc, "summary") do
      {:ok, citation_ids} ->
        has_source_excerpts? =
          Enum.any?(excerpt_to_doc, fn {_ex_id, doc_id} -> doc_id == source_doc_id end)

        cites_source? =
          Enum.any?(citation_ids, &(Map.get(excerpt_to_doc, &1) == source_doc_id))

        if not has_source_excerpts? or cites_source? do
          {:ok, citation_ids}
        else
          {:error,
           {:invalid_brief,
            [
              "summary_citation_excerpt_ids must cite at least one excerpt from the source document"
            ]}}
        end

      {:error, msg} ->
        {:error, {:invalid_brief, [msg]}}
    end
  end

  defp validate_periods(nil, _cited, _excerpt_to_doc), do: {:ok, []}

  defp validate_periods(list, cited_excerpt_ids, excerpt_to_doc) when is_list(list) do
    list
    |> Enum.with_index(1)
    |> Enum.map(fn {item, idx} ->
      validate_period(item, idx, cited_excerpt_ids, excerpt_to_doc)
    end)
    |> collect_results()
  end

  defp validate_periods(_other, _cited, _excerpt_to_doc),
    do: {:error, {:invalid_brief, ["periods must be a list"]}}

  defp validate_period(item, idx, cited_excerpt_ids, excerpt_to_doc) when is_map(item) do
    raw = stringify_top_keys(item)
    kind = normalize_optional_string(raw["kind"])
    label = normalize_optional_string(raw["label"])
    start_date = normalize_optional_date(raw["start_date"])
    end_date = normalize_optional_date(raw["end_date"])

    with :ok <- require_present(kind, "periods[#{idx}].kind"),
         :ok <- require_present(label, "periods[#{idx}].label"),
         :ok <- validate_optional_date(start_date, "periods[#{idx}].start_date"),
         :ok <- validate_optional_date(end_date, "periods[#{idx}].end_date"),
         {:ok, citation_ids} <-
           validate_claim_citations(
             raw["citation_excerpt_ids"],
             cited_excerpt_ids,
             excerpt_to_doc,
             "periods[#{idx}]"
           ) do
      {:ok,
       %{
         "kind" => kind,
         "label" => label,
         "start_date" => start_date,
         "end_date" => end_date,
         "citation_excerpt_ids" => citation_ids
       }}
    end
  end

  defp validate_period(_item, idx, _cited, _excerpt_to_doc),
    do: {:error, "periods[#{idx}] must be an object"}

  defp validate_obligations(nil, _cited, _excerpt_to_doc), do: {:ok, []}

  defp validate_obligations(list, cited_excerpt_ids, excerpt_to_doc) when is_list(list) do
    list
    |> Enum.with_index(1)
    |> Enum.map(fn {item, idx} ->
      validate_obligation(item, idx, cited_excerpt_ids, excerpt_to_doc)
    end)
    |> collect_results()
  end

  defp validate_obligations(_other, _cited, _excerpt_to_doc),
    do: {:error, {:invalid_brief, ["current_obligations must be a list"]}}

  defp validate_obligation(item, idx, cited_excerpt_ids, excerpt_to_doc) when is_map(item) do
    raw = stringify_top_keys(item)
    amount_cents = parse_int(raw["amount_cents"])
    currency = raw["currency"] |> normalize_optional_string() |> then(&(&1 && String.upcase(&1)))
    due_date = normalize_optional_date(raw["due_date"])
    reference = normalize_optional_string(raw["reference"])
    description = normalize_optional_string(raw["description"])

    with :ok <- validate_obligation_currency(amount_cents, currency, idx),
         :ok <- validate_optional_date(due_date, "current_obligations[#{idx}].due_date"),
         {:ok, citation_ids} <-
           validate_claim_citations(
             raw["citation_excerpt_ids"],
             cited_excerpt_ids,
             excerpt_to_doc,
             "current_obligations[#{idx}]"
           ) do
      {:ok,
       %{
         "amount_cents" => amount_cents,
         "currency" => currency,
         "due_date" => due_date,
         "reference" => reference,
         "description" => description,
         "citation_excerpt_ids" => citation_ids
       }}
    end
  end

  defp validate_obligation(_item, idx, _cited, _excerpt_to_doc),
    do: {:error, "current_obligations[#{idx}] must be an object"}

  defp validate_obligation_currency(nil, nil, _idx), do: :ok

  defp validate_obligation_currency(_amount, currency, idx) when is_binary(currency) do
    if Regex.match?(~r/\A[A-Z]{3}\z/, currency) do
      :ok
    else
      {:error, "current_obligations[#{idx}].currency must be a 3-letter ISO code"}
    end
  end

  defp validate_obligation_currency(amount, nil, idx) when is_integer(amount) do
    {:error, "current_obligations[#{idx}].currency is required when amount_cents is set"}
  end

  defp validate_relationships(nil, _cited, _excerpt_to_doc, _pack), do: {:ok, []}

  defp validate_relationships(list, cited_excerpt_ids, excerpt_to_doc, pack) when is_list(list) do
    list
    |> Enum.with_index(1)
    |> Enum.map(fn {item, idx} ->
      validate_relationship(item, idx, cited_excerpt_ids, excerpt_to_doc, pack)
    end)
    |> collect_results()
  end

  defp validate_relationships(_other, _cited, _excerpt_to_doc, _pack),
    do: {:error, {:invalid_brief, ["relationship_explanations must be a list"]}}

  defp validate_relationship(item, idx, cited_excerpt_ids, excerpt_to_doc, pack)
       when is_map(item) do
    raw = stringify_top_keys(item)
    related_doc_id = parse_int(raw["related_document_id"])
    rel_type = raw["relationship_type"]
    support_level = raw["support_level"]
    explanation = normalize_optional_string(raw["explanation"])

    with :ok <- validate_related_doc_id(related_doc_id, pack, idx),
         :ok <- validate_relationship_type(rel_type, idx),
         :ok <-
           validate_relationship_support_level(support_level, related_doc_id, rel_type, pack, idx),
         :ok <- require_present(explanation, "relationship_explanations[#{idx}].explanation"),
         {:ok, citation_ids} <-
           validate_claim_citations(
             raw["citation_excerpt_ids"],
             cited_excerpt_ids,
             excerpt_to_doc,
             "relationship_explanations[#{idx}]"
           ) do
      {:ok,
       %{
         "related_document_id" => related_doc_id,
         "relationship_type" => rel_type,
         "support_level" => support_level,
         "explanation" => explanation,
         "citation_excerpt_ids" => citation_ids
       }}
    end
  end

  defp validate_relationship(_item, idx, _cited, _excerpt_to_doc, _pack),
    do: {:error, "relationship_explanations[#{idx}] must be an object"}

  defp validate_related_doc_id(nil, _pack, _idx), do: :ok

  defp validate_related_doc_id(doc_id, pack, idx) do
    if MapSet.member?(pack.allowed_document_ids, doc_id) do
      :ok
    else
      {:error,
       "relationship_explanations[#{idx}] references document #{doc_id} outside the scoped evidence pack"}
    end
  end

  defp validate_relationship_type(nil, _idx), do: :ok
  defp validate_relationship_type(rel_type, _idx) when rel_type in @relationship_types, do: :ok

  defp validate_relationship_type(rel_type, idx),
    do:
      {:error,
       "relationship_explanations[#{idx}] has invalid relationship_type #{inspect(rel_type)}"}

  # Never allow the model to promote a machine suggestion or mere matter
  # co-member to `confirmed`: `confirmed` requires an exact user-confirmed
  # `{related_document_id, relationship_type}` edge in the evidence pack.
  defp validate_relationship_support_level("confirmed", related_doc_id, rel_type, pack, idx) do
    if is_integer(related_doc_id) and is_binary(rel_type) and
         MapSet.member?(pack.confirmed_relationships, {related_doc_id, rel_type}) do
      :ok
    else
      {:error,
       "relationship_explanations[#{idx}] claims confirmed #{inspect(rel_type)} support for document #{inspect(related_doc_id)} without a matching user-confirmed relationship"}
    end
  end

  defp validate_relationship_support_level("inferred", _related_doc_id, _rel_type, _pack, _idx),
    do: :ok

  defp validate_relationship_support_level(_other, _related_doc_id, _rel_type, _pack, idx),
    do: {:error, "relationship_explanations[#{idx}].support_level must be confirmed or inferred"}

  defp validate_claim_citations(ids, cited_excerpt_ids, excerpt_to_doc, label)
       when is_list(ids) and ids != [] do
    parsed = Enum.map(ids, &parse_int/1)

    cond do
      Enum.any?(parsed, &is_nil/1) ->
        {:error, "#{label} citation_excerpt_ids must contain integer excerpt IDs"}

      not Enum.all?(parsed, &Map.has_key?(excerpt_to_doc, &1)) ->
        {:error,
         "#{label} citation_excerpt_ids contains an excerpt outside the scoped evidence pack"}

      not Enum.all?(parsed, &MapSet.member?(cited_excerpt_ids, &1)) ->
        {:error, "#{label} citation_excerpt_ids must reference excerpts listed in evidence"}

      true ->
        {:ok, Enum.uniq(parsed)}
    end
  end

  defp validate_claim_citations(_ids, _cited, _excerpt_to_doc, label) do
    {:error, "#{label} must include at least one valid citation_excerpt_ids entry"}
  end

  defp validate_unknowns(nil), do: {:ok, []}

  defp validate_unknowns(list) when is_list(list) do
    cleaned =
      list
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    {:ok, cleaned}
  end

  defp validate_unknowns(_other), do: {:error, {:invalid_brief, ["unknowns must be a list"]}}

  defp collect_results(results) do
    case Enum.split_with(results, &match?({:ok, _}, &1)) do
      {oks, []} -> {:ok, Enum.map(oks, fn {:ok, val} -> val end)}
      {_oks, errs} -> {:error, {:invalid_brief, Enum.map(errs, fn {:error, msg} -> msg end)}}
    end
  end

  defp require_present(nil, label), do: {:error, "#{label} must not be blank"}
  defp require_present(_val, _label), do: :ok

  defp validate_optional_date(nil, _label), do: :ok

  defp validate_optional_date(date_str, label) when is_binary(date_str) do
    case Date.from_iso8601(date_str) do
      {:ok, _date} -> :ok
      {:error, _} -> {:error, "#{label} must be an ISO-8601 date (YYYY-MM-DD)"}
    end
  end

  defp validate_optional_date(_other, label),
    do: {:error, "#{label} must be an ISO-8601 date (YYYY-MM-DD)"}

  defp normalize_optional_date(%Date{} = date), do: Date.to_iso8601(date)
  defp normalize_optional_date(value), do: normalize_optional_string(value)

  defp normalize_optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_string(_value), do: nil

  defp parse_int(value) when is_integer(value), do: value

  defp parse_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp parse_int(_value), do: nil

  defp stringify_top_keys(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end
end
