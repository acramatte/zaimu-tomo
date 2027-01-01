defmodule ZaimuTomo.Datasets.ExtractorEval.Scoring do
  @moduledoc "Pure, deterministic invoice extraction scorer and aggregator."

  alias ZaimuTomo.Datasets.Splits

  @strict_fields ~w(amount_to_pay_cents currency invoice_date invoice_number)
  @split_order ~w(train validation test)

  @legal_suffixes ~w(
    sa ag gmbh sarl sàrl inc llc ltd limited pbc sas sasu eurl corp corporation plc co srl bv nv
    kg ohg ug se ab oy snc a/s
  )
  @compound_suffixes [
    ~w(gmbh & co kg),
    ~w(gmbh und co kg),
    ~w(& co kg),
    ~w(und co kg),
    ~w(& co),
    ~w(sà rl),
    ~w(sa rl)
  ]
  @spelled_suffixes ~w(sàrl sarl llc srl sas pbc plc sa ag bv nv kg se)
  @multi_token_suffixes @compound_suffixes ++ Enum.map(@spelled_suffixes, &String.graphemes/1)
  # Try compound forms before single tokens, working from the end of the name.
  @reversed_suffixes Enum.map(@multi_token_suffixes, &Enum.reverse/1) ++
                       Enum.map(@legal_suffixes, &List.wrap/1)

  @hygiene_rules [
    {:multiline, ~r/[\r\n]/},
    {:email, ~r/\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/},
    {:iban, ~r/\b[A-Z]{2}\d{2}(?:\s?[A-Z0-9]{4}){3,7}\b/i},
    {:vat_uid,
     ~r/(?:\bCHE[- ]?\d{3}[.\s]?\d{3}[.\s]?\d{3}\b|(?i:\b(?:VAT|TVA|MWST|UID|UST-ID)(?:\s*(?:NO\.?|NR\.?|ID))?(?:\s*[:#]\s*|\s+)(?=(?:[A-Z0-9.\s-]*\d){4})(?:[A-Z]{2}\s?)?(?=[A-Z0-9.-]*\d)[A-Z0-9.-]+(?:[.\s-][A-Z0-9.-]+){0,4}\b))/},
    {:phone, ~r/(?:\+|00)\d{1,3}[\s.-]?\(?\d{1,4}\)?[\s.-]?\d{2,4}[\s.-]?\d{2,4}/},
    {:postal_address,
     ~r/(?:\b(?:CH|DE|FR|AT|IT|NL|BE|LU)-\d{4,5}\b|,\s*\d{4,5}\s+\p{L}{2,}|\b(?:postfach|case\s+postale|p\.?\s*o\.?\s*box)\b|\b\p{L}+(?:strasse|straße|weg|platz|gasse|allee)\s+\d+\b|\b\d+\s+\p{L}+\s+(?:street|st\.|avenue|ave\.|road|rd\.|blvd\.|boulevard|drive|dr\.|lane|ln\.)|\b(?:rue|avenue|boulevard|route|chemin|place|impasse|allée)\s+(?:de\s+|du\s+|des\s+|d'|la\s+|le\s+|l')?\p{L}+[^\n]*\b\d+\b)/iu}
  ]

  @doc false
  @spec default_case_limit() :: non_neg_integer()
  def default_case_limit, do: 15

  @doc false
  @spec split_order() :: [String.t()]
  def split_order, do: @split_order

  @doc false
  @spec strict_fields() :: [String.t()]
  def strict_fields, do: @strict_fields

  @doc false
  @spec core_fields() :: [String.t()]
  def core_fields, do: @strict_fields ++ ["issuer"]

  @doc false
  @spec hygiene_kinds() :: [atom()]
  def hygiene_kinds, do: Keyword.keys(@hygiene_rules)

  @doc "Returns sorted violation kinds for non-merchant details in an issuer."
  @spec issuer_hygiene_violations(String.t() | nil) :: [atom()]
  def issuer_hygiene_violations(nil), do: []

  def issuer_hygiene_violations(issuer) when is_binary(issuer) do
    issuer |> issuer_hygiene_matches() |> unique_sorted_kinds()
  end

  defp unique_sorted_kinds(matches), do: :lists.usort(Keyword.keys(matches))

  defp issuer_hygiene_matches(nil), do: []

  defp issuer_hygiene_matches(issuer) when is_binary(issuer) do
    for {kind, regex} <- @hygiene_rules,
        [match | _] <- Regex.scan(regex, issuer) do
      {kind, normalize_hygiene_match(kind, match)}
    end
  end

  defp normalize_hygiene_match(:multiline, _match), do: "\n"

  defp normalize_hygiene_match(_kind, match) do
    match |> String.trim() |> String.downcase() |> String.replace(~r/\s+/, " ")
  end

  @doc "Normalizes an issuer, ignoring trailing legal forms such as S.A., S.à r.l. and GmbH & Co KG."
  @spec normalize_issuer_loose(String.t() | nil) :: String.t() | nil
  def normalize_issuer_loose(issuer) when is_nil(issuer) or is_binary(issuer),
    do: loose_name(Splits.normalize_issuer(issuer))

  defp loose_name(nil), do: nil

  defp loose_name(name) do
    tokens = String.split(name, ~r/[,;\s]+/, trim: true)
    keys = tokens |> Enum.reverse() |> Enum.map(&String.replace(&1, ".", ""))

    case name_token_count(keys) do
      0 -> name
      size -> tokens |> Enum.take(size) |> Enum.join(" ")
    end
  end

  defp name_token_count(keys) do
    case Enum.find(@reversed_suffixes, &List.starts_with?(keys, &1)) do
      nil -> length(keys)
      suffix -> name_token_count(Enum.drop(keys, length(suffix)))
    end
  end

  @doc "Computes token-level F1 in `0.0..1.0` for two optional payment reasons."
  @spec reason_token_f1(String.t() | nil, String.t() | nil) :: float()
  def reason_token_f1(pred, truth), do: reason_score(pred, truth).token_f1

  defp reason_score(pred, truth) do
    case {blank?(pred), blank?(truth)} do
      {true, true} -> %{null_match: true, token_f1: 1.0}
      {false, false} -> %{null_match: true, token_f1: token_set_f1(pred, truth)}
      _ -> %{null_match: false, token_f1: 0.0}
    end
  end

  defp tokenize_reason(text) when is_binary(text) do
    for [token] <- Regex.scan(~r/[\p{L}\p{N}]{2,}/u, String.downcase(text)),
        into: MapSet.new(),
        do: token
  end

  defp token_set_f1(pred, truth) do
    actual = tokenize_reason(pred)
    expected = tokenize_reason(truth)
    size = MapSet.size(actual) + MapSet.size(expected)
    overlap = MapSet.size(MapSet.intersection(actual, expected))
    if size == 0, do: 1.0, else: safe_rate(2.0 * overlap, size)
  end

  defp blank?(nil), do: true
  defp blank?(val) when is_binary(val), do: String.trim(val) == ""
  defp blank?(_), do: false

  @doc "Scores one prediction against its ground truth, counting failed extractions as misses."
  @spec score_sample(map()) :: map()
  def score_sample(sample) when is_map(sample) do
    truth = Map.get(sample, "ground_truth") || %{}
    status = Map.get(sample, "status") || "error"
    results = score_fields(sample_prediction(status, sample), truth)
    issuer = results["issuer"]
    strict_misses = Enum.reject(@strict_fields, &results[&1].match)
    clean? = issuer.hygiene_violations == []
    mismatches = if issuer.match and clean?, do: strict_misses, else: strict_misses ++ ["issuer"]

    %{
      document_id: sample["document_id"],
      run: sample_run(sample),
      split: Map.get(sample, "split") || "unknown",
      challenge_eval: sample["challenge_eval"] == true,
      status: status,
      error: sample["error"],
      meta: Map.get(sample, "meta") || %{},
      field_results: results,
      core_4_exact: strict_misses == [],
      core_5_exact: mismatches == [],
      core_5_clean: strict_misses == [] and issuer.loose_match and clean?,
      mismatched_fields: mismatches,
      hygiene_violations: Enum.map(issuer.hygiene_violations, &Atom.to_string/1),
      truth_hygiene_violations: Enum.map(issuer.truth_hygiene_violations, &Atom.to_string/1)
    }
  end

  defp sample_run(%{"run" => run}) when is_integer(run) and run >= 1, do: run
  defp sample_run(_sample), do: 1

  defp sample_prediction("ok", sample), do: Map.get(sample, "prediction") || %{}
  defp sample_prediction(_status, _sample), do: nil

  defp score_fields(pred, truth) do
    issuer = score_issuer(pred, truth)

    strict =
      Map.new(@strict_fields, fn field ->
        match = not is_nil(pred) and strict_match?(field, pred[field], truth[field])
        {field, %{match: match}}
      end)

    reason =
      if pred,
        do: reason_score(pred["reason_for_payment"], truth["reason_for_payment"]),
        else: %{null_match: false, token_f1: 0.0}

    Map.merge(strict, %{"issuer" => issuer, "reason_for_payment" => reason})
  end

  defp score_issuer(nil, truth) do
    %{
      match: false,
      loose_match: false,
      hygiene_violations: [],
      truth_hygiene_violations: issuer_hygiene_violations(truth["issuer"])
    }
  end

  defp score_issuer(pred, truth) do
    issuer = pred["issuer"]
    truth_issuer = truth["issuer"]
    existing = issuer_hygiene_matches(truth_issuer)
    introduced = issuer_hygiene_matches(issuer) -- existing
    actual = Splits.normalize_issuer(issuer)
    expected = Splits.normalize_issuer(truth_issuer)

    %{
      match: not is_nil(expected) and actual == expected,
      loose_match: not is_nil(expected) and loose_name(actual) == loose_name(expected),
      hygiene_violations: unique_sorted_kinds(introduced),
      truth_hygiene_violations: unique_sorted_kinds(existing)
    }
  end

  defp strict_match?("amount_to_pay_cents", a, b), do: is_integer(a) and a === b
  defp strict_match?("invoice_number", a, b), do: invoice_number(a) == invoice_number(b)
  defp strict_match?(_, a, b) when not is_binary(a) or not is_binary(b), do: false
  defp strict_match?("invoice_date", a, b), do: String.trim(a) == String.trim(b)

  defp strict_match?("currency", a, b),
    do: String.upcase(String.trim(a)) == String.upcase(String.trim(b))

  defp invoice_number(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() |> String.replace(~r/\s+/, " ") do
      "" -> nil
      normalized -> normalized
    end
  end

  defp invoice_number(_), do: nil

  @doc "Aggregates scored samples by cohort, with operational stats and bounded PII-free cases."
  @spec summarize([map()], keyword()) :: map()
  def summarize(samples, opts \\ []) when is_list(samples) do
    case_limit = Keyword.get(opts, :case_limit, default_case_limit())

    by_split =
      for split <- @split_order,
          subset = Enum.filter(samples, &(&1.split == split)),
          subset != [],
          into: %{},
          do: {split, aggregate_group(subset)}

    challenge = Enum.filter(samples, & &1.challenge_eval)

    %{
      overall: aggregate_group(samples),
      by_split: by_split,
      challenge: if(challenge != [], do: aggregate_group(challenge)),
      operational: aggregate_operational(samples),
      cases: select_failure_cases(samples, case_limit),
      stability: summarize_runs(samples, case_limit: case_limit)
    }
  end

  @doc "Summarizes multi-run score range, pass^N/pass@N consistency, and flaky documents."
  @spec summarize_runs([map()], keyword()) :: map() | nil
  def summarize_runs(samples, opts \\ []) when is_list(samples) do
    case_limit = Keyword.get(opts, :case_limit, default_case_limit())
    by_run = samples |> Enum.group_by(&Map.get(&1, :run, 1)) |> Enum.sort_by(&elem(&1, 0))

    if length(by_run) <= 1 do
      nil
    else
      build_stability(by_run, samples, case_limit)
    end
  end

  defp build_stability(by_run, samples, case_limit) do
    runs = length(by_run)
    per_run = Enum.map(by_run, &summarize_single_run/1)
    by_doc = Enum.group_by(samples, & &1.document_id)
    doc_count = map_size(by_doc)
    {pass_all, pass_any, flaky} = classify_doc_stability(by_doc, runs)

    %{
      runs: runs,
      docs_per_run: doc_count,
      core_4_exact: metric_range(per_run, :core_4_exact_rate),
      core_5_exact: metric_range(per_run, :core_5_exact_rate),
      core_5_clean: metric_range(per_run, :core_5_clean_rate),
      pass_all_core_5_count: pass_all,
      pass_all_core_5_rate: safe_rate(pass_all, doc_count),
      pass_any_core_5_count: pass_any,
      pass_any_core_5_rate: safe_rate(pass_any, doc_count),
      flaky_count: length(flaky),
      flaky_rate: safe_rate(length(flaky), doc_count),
      flaky_cases:
        flaky
        |> Enum.sort_by(&{&1.pass_count, to_string(&1.document_id)})
        |> Enum.take(case_limit),
      per_run: per_run
    }
  end

  defp summarize_single_run({run, run_samples}) do
    g = aggregate_group(run_samples)

    %{
      run: run,
      count: g.count,
      success_rate: g.success_rate,
      core_4_exact_rate: g.core_4_exact_rate,
      core_5_exact_rate: g.core_5_exact_rate,
      core_5_clean_rate: g.core_5_clean_rate,
      issuer_hygiene_violation_count: g.issuer_hygiene_violation_count
    }
  end

  defp classify_doc_stability(by_doc, runs) do
    Enum.reduce(by_doc, {0, 0, []}, fn {doc_id, doc_samples}, {all_acc, any_acc, flaky_acc} ->
      passes = Enum.count(doc_samples, & &1.core_5_exact)
      all_pass? = passes == runs
      any_pass? = passes > 0

      flaky_acc =
        if any_pass? and not all_pass?,
          do: [flaky_case(doc_id, doc_samples, passes, runs) | flaky_acc],
          else: flaky_acc

      {all_acc + if(all_pass?, do: 1, else: 0), any_acc + if(any_pass?, do: 1, else: 0),
       flaky_acc}
    end)
  end

  defp flaky_case(doc_id, [first | _] = doc_samples, passes, runs) do
    failed_fields =
      doc_samples
      |> Enum.flat_map(& &1.mismatched_fields)
      |> Enum.uniq()
      |> Enum.sort()

    %{
      document_id: doc_id,
      split: first.split,
      challenge_eval: first.challenge_eval,
      pass_count: passes,
      runs: runs,
      failed_fields: failed_fields
    }
  end

  defp metric_range(per_run, key) do
    case for(row <- per_run, val = Map.get(row, key), is_number(val), do: val) do
      [] ->
        %{mean: nil, min: nil, max: nil, spread: nil}

      values ->
        min_v = Enum.min(values)
        max_v = Enum.max(values)

        %{
          mean: Float.round(Enum.sum(values) / length(values), 4),
          min: min_v,
          max: max_v,
          spread: Float.round(max_v - min_v, 4)
        }
    end
  end

  @doc "Aggregates accuracy and hygiene metrics for a single cohort of scored samples."
  @spec aggregate_group([map()]) :: map()
  def aggregate_group(samples) when is_list(samples) do
    count = length(samples)
    succeeded = Enum.count(samples, &(&1.status == "ok"))
    core_4_count = Enum.count(samples, & &1.core_4_exact)
    core_5_count = Enum.count(samples, & &1.core_5_exact)
    core_5_clean_count = Enum.count(samples, & &1.core_5_clean)
    hygiene_count = Enum.count(samples, &(&1.hygiene_violations != []))
    truth_hygiene_count = Enum.count(samples, &(&1.truth_hygiene_violations != []))

    by_kind = Enum.frequencies(Enum.flat_map(samples, & &1.hygiene_violations))
    truth_by_kind = Enum.frequencies(Enum.flat_map(samples, & &1.truth_hygiene_violations))
    errors = for s <- samples, s.status != "ok", do: s.error || "unknown"

    %{
      count: count,
      succeeded: succeeded,
      failed: count - succeeded,
      success_rate: safe_rate(succeeded, count),
      error_counts: Enum.frequencies(errors),
      core_4_exact_count: core_4_count,
      core_4_exact_rate: safe_rate(core_4_count, count),
      core_5_exact_count: core_5_count,
      core_5_exact_rate: safe_rate(core_5_count, count),
      core_5_clean_count: core_5_clean_count,
      core_5_clean_rate: safe_rate(core_5_clean_count, count),
      issuer_hygiene_violation_count: hygiene_count,
      issuer_hygiene_violation_rate: safe_rate(hygiene_count, count),
      issuer_hygiene_by_kind: by_kind,
      truth_hygiene_violation_count: truth_hygiene_count,
      truth_hygiene_by_kind: truth_by_kind,
      per_field: aggregate_per_field(samples, count, hygiene_count)
    }
  end

  defp aggregate_per_field(samples, count, hygiene_count) do
    strict =
      for field <- @strict_fields, into: %{} do
        matches = Enum.count(samples, & &1.field_results[field].match)

        {field,
         %{matches: matches, mismatches: count - matches, accuracy: safe_rate(matches, count)}}
      end

    issuer_exact = Enum.count(samples, & &1.field_results["issuer"].match)
    issuer_loose = Enum.count(samples, & &1.field_results["issuer"].loose_match)

    issuer_clean_exact =
      Enum.count(samples, &(&1.field_results["issuer"].match and &1.hygiene_violations == []))

    reason_null = Enum.count(samples, & &1.field_results["reason_for_payment"].null_match)
    total_f1 = Enum.reduce(samples, 0.0, &(&2 + &1.field_results["reason_for_payment"].token_f1))

    strict
    |> Map.put("issuer", %{
      exact_matches: issuer_exact,
      loose_matches: issuer_loose,
      clean_exact_matches: issuer_clean_exact,
      hygiene_violations: hygiene_count,
      exact_accuracy: safe_rate(issuer_exact, count),
      loose_accuracy: safe_rate(issuer_loose, count),
      clean_exact_accuracy: safe_rate(issuer_clean_exact, count)
    })
    |> Map.put("reason_for_payment", %{
      null_matches: reason_null,
      null_agreement_rate: safe_rate(reason_null, count),
      avg_token_f1: safe_rate(total_f1, count)
    })
  end

  defp aggregate_operational(samples) do
    latencies = Enum.sort(measurements(samples, ["latency_ms"]))
    input_tokens = measurements(samples, ["usage", "input_tokens"])
    output_tokens = measurements(samples, ["usage", "output_tokens"])
    costs = measurements(samples, ["usage", "total_cost"])

    %{
      latency_p50_ms: percentile(latencies, 0.50),
      latency_p95_ms: percentile(latencies, 0.95),
      avg_latency_ms: safe_avg(latencies),
      total_input_tokens: Enum.sum(input_tokens),
      total_output_tokens: Enum.sum(output_tokens),
      avg_input_tokens: safe_avg(input_tokens),
      avg_output_tokens: safe_avg(output_tokens),
      total_cost: if(costs == [], do: nil, else: Float.round(Enum.sum(costs) * 1.0, 6))
    }
  end

  defp measurements(samples, path) do
    for sample <- samples, value = get_in(sample, [:meta | path]), is_number(value), do: value
  end

  defp select_failure_cases(samples, case_limit) do
    samples
    |> Enum.filter(fn s -> s.status != "ok" or not s.core_5_exact end)
    |> Enum.sort_by(fn s ->
      {s.status == "ok", if(s.core_4_exact, do: 1, else: 0), -length(s.mismatched_fields),
       to_string(s.document_id)}
    end)
    |> Enum.uniq_by(& &1.document_id)
    |> Enum.take(case_limit)
    |> Enum.map(fn s ->
      %{
        document_id: s.document_id,
        split: s.split,
        challenge_eval: s.challenge_eval,
        status: s.status,
        error: s.error,
        finish_reason: get_in(s, [:meta, "finish_reason"]),
        mismatched_fields: s.mismatched_fields,
        hygiene_violations: s.hygiene_violations
      }
    end)
  end

  defp safe_rate(_num, 0), do: nil
  defp safe_rate(num, den), do: Float.round(num / den, 4)

  defp safe_avg([]), do: nil
  defp safe_avg(values), do: Float.round(Enum.sum(values) / length(values), 2)

  defp percentile([], _p), do: nil
  defp percentile(sorted, p), do: Enum.at(sorted, ceil(length(sorted) * p) - 1)
end
