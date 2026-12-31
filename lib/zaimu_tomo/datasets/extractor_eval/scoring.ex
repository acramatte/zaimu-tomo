defmodule ZaimuTomo.Datasets.ExtractorEval.Scoring do
  @moduledoc """
  Deterministic, PII-free scoring for offline invoice extractor evaluation.

  Scores each extracted field against human-reviewed `extracted_faithful` ground
  truth without requiring an LLM judge:

    * Strict fields (`amount_to_pay_cents`, `currency`, `invoice_date`,
      `invoice_number`): exact normalized equality.
    * `issuer`: normalized exact match, legal-suffix-tolerant match, and
      deterministic hygiene checks for leaked addresses, postal codes, IBANs,
      VAT/UID numbers, emails, phone numbers, or multiline strings.
    * `reason_for_payment`: tracked separately via null-agreement and token F1
      so benign phrasing differences do not fail core extraction accuracy.

  Failed extractions remain in the denominator of all accuracy metrics so
  operational failures never inflate accuracy.
  """

  alias ZaimuTomo.Datasets.Splits

  @strict_fields ~w(amount_to_pay_cents currency invoice_date invoice_number)
  @core_fields ~w(amount_to_pay_cents currency invoice_date invoice_number issuer)
  @all_fields ~w(amount_to_pay_cents currency invoice_date invoice_number issuer reason_for_payment)
  @split_order ~w(train validation test)

  @legal_suffixes MapSet.new(~w(
    sa ag gmbh sarl sàrl inc llc ltd limited pbc sas corp corporation plc co srl bv nv
  ))

  @hygiene_rules [
    {:multiline, ~r/[\r\n]/},
    {:email, ~r/\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/},
    {:iban, ~r/\b[A-Z]{2}\d{2}(?:\s?[A-Z0-9]{4}){3,7}\b/i},
    {:vat_uid,
     ~r/(?:\bCHE[- ]?\d{3}[.\s]?\d{3}[.\s]?\d{3}\b|(?i:\b(?:VAT|TVA|MWST|UID|UST-ID)(?:\s*(?:NO\.?|NR\.?|ID))?(?:\s*[:#]\s*|\s+)(?=(?:[A-Z0-9-]*\d){4})[A-Z0-9-]{4,}\b))/},
    {:phone, ~r/(?:\+|00)\d{1,3}[\s.-]?\(?\d{1,4}\)?[\s.-]?\d{2,4}[\s.-]?\d{2,4}/},
    {:postal_address,
     ~r/(?:\b(?:CH|DE|FR|AT|IT|NL|BE|LU)-\d{4,5}\b|,\s*\d{4,5}\s+\p{L}{2,}|\b(?:postfach|case\s+postale|p\.?\s*o\.?\s*box)\b|\b\p{L}+(?:strasse|straße|weg|platz|gasse|allee)\s+\d+\b|\b\d+\s+\p{L}+\s+(?:street|st\.|avenue|ave\.|road|rd\.|blvd\.|boulevard|drive|dr\.|lane|ln\.)|\b(?:rue|avenue|boulevard|route|chemin|place|impasse|allée)\s+(?:de\s+|du\s+|des\s+|d'|la\s+|le\s+|l')?\p{L}+[^\n]*\b\d+\b)/iu}
  ]

  @doc "Lists the 4 strict deterministic invoice fields."
  @spec strict_fields() :: [String.t()]
  def strict_fields, do: @strict_fields

  @doc "Lists the 5 core invoice fields (4 strict fields + issuer)."
  @spec core_fields() :: [String.t()]
  def core_fields, do: @core_fields

  @doc "Lists all 6 invoice fields."
  @spec all_fields() :: [String.t()]
  def all_fields, do: @all_fields

  @doc """
  Detects non-merchant details leaked into an extracted `issuer` string.
  Returns a sorted list of violation atoms.
  """
  @spec issuer_hygiene_violations(String.t() | nil) :: [atom()]
  def issuer_hygiene_violations(nil), do: []

  def issuer_hygiene_violations(issuer) when is_binary(issuer) do
    for {kind, regex} <- @hygiene_rules, Regex.match?(regex, issuer), do: kind
  end

  @doc """
  Normalizes an issuer name while tolerating trailing legal-form suffixes
  (such as `SA`, `AG`, `GmbH`, `Inc.`, `LLC`, `PBC`).
  """
  @spec normalize_issuer_loose(String.t() | nil) :: String.t() | nil
  def normalize_issuer_loose(nil), do: nil

  def normalize_issuer_loose(issuer) when is_binary(issuer) do
    case Splits.normalize_issuer(issuer) do
      nil ->
        nil

      normalized ->
        tokens =
          normalized
          |> String.replace(~r/[,.;]+/, " ")
          |> String.split(~r/\s+/, trim: true)
          |> drop_trailing_legal_suffixes()

        case tokens do
          [] -> normalized
          _ -> Enum.join(tokens, " ")
        end
    end
  end

  @doc """
  Computes token-level F1 similarity in `0.0..1.0` between two optional
  `reason_for_payment` strings.
  """
  @spec reason_token_f1(String.t() | nil, String.t() | nil) :: float()
  def reason_token_f1(pred, truth) do
    pred_blank? = blank?(pred)
    truth_blank? = blank?(truth)

    cond do
      pred_blank? and truth_blank? -> 1.0
      pred_blank? or truth_blank? -> 0.0
      true -> token_set_f1(tokenize_reason(pred), tokenize_reason(truth))
    end
  end

  @doc """
  Scores one evaluated record (with `"ground_truth"`, `"prediction"`, `"status"`,
  `"error"`, `"split"`, `"challenge_eval"`, and `"meta"`).
  """
  @spec score_sample(map()) :: map()
  def score_sample(sample) when is_map(sample) do
    truth = Map.get(sample, "ground_truth") || %{}
    status = Map.get(sample, "status") || "error"
    field_results = score_fields(sample_prediction(status, sample), truth)
    issuer_result = field_results["issuer"]
    hygiene = issuer_result.hygiene_violations
    truth_hygiene = issuer_result.truth_hygiene_violations
    flags = core_pass_flags(field_results, hygiene)

    %{
      document_id: sample["document_id"],
      split: Map.get(sample, "split") || "unknown",
      challenge_eval: sample["challenge_eval"] == true,
      status: status,
      error: sample["error"],
      meta: Map.get(sample, "meta") || %{},
      field_results: field_results,
      core_4_exact: flags.core_4_exact,
      core_5_exact: flags.core_5_exact,
      core_5_clean: flags.core_5_clean,
      mismatched_fields: mismatched_core_fields(field_results, hygiene),
      hygiene_violations: Enum.map(hygiene, &Atom.to_string/1),
      truth_hygiene_violations: Enum.map(truth_hygiene, &Atom.to_string/1)
    }
  end

  defp sample_prediction("ok", sample), do: Map.get(sample, "prediction") || %{}
  defp sample_prediction(_status, _sample), do: nil

  defp core_pass_flags(field_results, hygiene) do
    core_4_exact = Enum.all?(@strict_fields, &field_results[&1].match)
    issuer_result = field_results["issuer"]
    clean_hygiene? = hygiene == []

    %{
      core_4_exact: core_4_exact,
      core_5_exact: core_4_exact and issuer_result.match and clean_hygiene?,
      core_5_clean: core_4_exact and issuer_result.loose_match and clean_hygiene?
    }
  end

  defp mismatched_core_fields(field_results, hygiene) do
    Enum.filter(@core_fields, fn
      "issuer" -> not field_results["issuer"].match or hygiene != []
      field -> not field_results[field].match
    end)
  end

  @doc """
  Aggregates a list of scored samples into overall metrics, per-split metrics,
  challenge-subset metrics, operational stats, and bounded PII-free failure
  cases.
  """
  @spec summarize([map()], keyword()) :: map()
  def summarize(scored_samples, opts \\ []) when is_list(scored_samples) do
    case_limit = Keyword.get(opts, :case_limit, 15)

    by_split =
      @split_order
      |> Enum.map(fn split ->
        subset = Enum.filter(scored_samples, &(&1.split == split))
        {split, aggregate_group(subset)}
      end)
      |> Enum.reject(fn {_split, metrics} -> metrics.count == 0 end)
      |> Map.new()

    challenge_samples = Enum.filter(scored_samples, & &1.challenge_eval)

    %{
      overall: aggregate_group(scored_samples),
      by_split: by_split,
      challenge: if(challenge_samples == [], do: nil, else: aggregate_group(challenge_samples)),
      operational: aggregate_operational(scored_samples),
      cases: select_failure_cases(scored_samples, case_limit)
    }
  end

  @doc """
  Aggregates accuracy and hygiene metrics for a single cohort of scored samples.
  """
  @spec aggregate_group([map()]) :: map()
  def aggregate_group(samples) when is_list(samples) do
    count = length(samples)
    succeeded = Enum.count(samples, &(&1.status == "ok"))
    failed = count - succeeded
    core_4_count = Enum.count(samples, & &1.core_4_exact)
    core_5_count = Enum.count(samples, & &1.core_5_exact)
    core_5_clean_count = Enum.count(samples, & &1.core_5_clean)
    hygiene_count = Enum.count(samples, &(&1.hygiene_violations != []))
    truth_hygiene_count = Enum.count(samples, &(&1.truth_hygiene_violations != []))

    hygiene_by_kind =
      samples
      |> Enum.flat_map(& &1.hygiene_violations)
      |> Enum.frequencies()

    truth_hygiene_by_kind =
      samples
      |> Enum.flat_map(& &1.truth_hygiene_violations)
      |> Enum.frequencies()

    error_counts =
      samples
      |> Enum.filter(&(&1.status != "ok"))
      |> Enum.frequencies_by(&(&1.error || "unknown"))

    %{
      count: count,
      succeeded: succeeded,
      failed: failed,
      success_rate: safe_rate(succeeded, count),
      error_counts: error_counts,
      core_4_exact_count: core_4_count,
      core_4_exact_rate: safe_rate(core_4_count, count),
      core_5_exact_count: core_5_count,
      core_5_exact_rate: safe_rate(core_5_count, count),
      core_5_clean_count: core_5_clean_count,
      core_5_clean_rate: safe_rate(core_5_clean_count, count),
      issuer_hygiene_violation_count: hygiene_count,
      issuer_hygiene_violation_rate: safe_rate(hygiene_count, count),
      issuer_hygiene_by_kind: hygiene_by_kind,
      truth_hygiene_violation_count: truth_hygiene_count,
      truth_hygiene_by_kind: truth_hygiene_by_kind,
      per_field: aggregate_per_field(samples, count)
    }
  end

  defp aggregate_per_field(samples, count) do
    strict =
      Map.new(@strict_fields, fn field ->
        matches = Enum.count(samples, & &1.field_results[field].match)

        {field,
         %{matches: matches, mismatches: count - matches, accuracy: safe_rate(matches, count)}}
      end)

    issuer_exact = Enum.count(samples, & &1.field_results["issuer"].match)
    issuer_loose = Enum.count(samples, & &1.field_results["issuer"].loose_match)

    issuer_clean_exact =
      Enum.count(samples, fn s ->
        s.field_results["issuer"].match and s.hygiene_violations == []
      end)

    issuer_hygiene = Enum.count(samples, &(&1.hygiene_violations != []))

    reason_null = Enum.count(samples, & &1.field_results["reason_for_payment"].null_match)

    avg_reason_f1 =
      if count == 0 do
        nil
      else
        total_f1 =
          Enum.reduce(samples, 0.0, fn s, acc ->
            acc + s.field_results["reason_for_payment"].token_f1
          end)

        Float.round(total_f1 / count, 4)
      end

    strict
    |> Map.put("issuer", %{
      exact_matches: issuer_exact,
      loose_matches: issuer_loose,
      clean_exact_matches: issuer_clean_exact,
      hygiene_violations: issuer_hygiene,
      exact_accuracy: safe_rate(issuer_exact, count),
      loose_accuracy: safe_rate(issuer_loose, count),
      clean_exact_accuracy: safe_rate(issuer_clean_exact, count)
    })
    |> Map.put("reason_for_payment", %{
      null_matches: reason_null,
      null_agreement_rate: safe_rate(reason_null, count),
      avg_token_f1: avg_reason_f1
    })
  end

  defp aggregate_operational(samples) do
    latencies =
      samples
      |> Enum.map(&get_in(&1, [:meta, "latency_ms"]))
      |> Enum.filter(&is_number/1)
      |> Enum.sort()

    input_tokens =
      samples
      |> Enum.map(&get_in(&1, [:meta, "usage", "input_tokens"]))
      |> Enum.filter(&is_number/1)

    output_tokens =
      samples
      |> Enum.map(&get_in(&1, [:meta, "usage", "output_tokens"]))
      |> Enum.filter(&is_number/1)

    costs =
      samples
      |> Enum.map(&get_in(&1, [:meta, "usage", "total_cost"]))
      |> Enum.filter(&is_number/1)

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

  defp select_failure_cases(samples, case_limit) do
    samples
    |> Enum.filter(fn s -> s.status != "ok" or not s.core_5_exact end)
    |> Enum.sort_by(fn s ->
      {if(s.status != "ok", do: 0, else: 1), if(s.core_4_exact, do: 1, else: 0),
       -length(s.mismatched_fields), to_string(s.document_id)}
    end)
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

  defp score_fields(nil, truth) do
    truth_hygiene = issuer_hygiene_violations(truth["issuer"])

    %{
      "amount_to_pay_cents" => %{match: false},
      "currency" => %{match: false},
      "invoice_date" => %{match: false},
      "invoice_number" => %{match: false},
      "issuer" => %{
        match: false,
        loose_match: false,
        hygiene_violations: [],
        truth_hygiene_violations: truth_hygiene
      },
      "reason_for_payment" => %{null_match: false, token_f1: 0.0}
    }
  end

  defp score_fields(pred, truth) do
    pred_issuer = pred["issuer"]
    truth_issuer = truth["issuer"]
    truth_hygiene = issuer_hygiene_violations(truth_issuer)
    introduced_hygiene = issuer_hygiene_violations(pred_issuer) -- truth_hygiene

    exact_issuer? =
      Splits.normalize_issuer(pred_issuer) == Splits.normalize_issuer(truth_issuer) and
        not is_nil(Splits.normalize_issuer(truth_issuer))

    loose_issuer? =
      normalize_issuer_loose(pred_issuer) == normalize_issuer_loose(truth_issuer) and
        not is_nil(normalize_issuer_loose(truth_issuer))

    %{
      "amount_to_pay_cents" => %{
        match: match_integer(pred["amount_to_pay_cents"], truth["amount_to_pay_cents"])
      },
      "currency" => %{match: match_currency(pred["currency"], truth["currency"])},
      "invoice_date" => %{match: match_trimmed(pred["invoice_date"], truth["invoice_date"])},
      "invoice_number" => %{
        match: match_invoice_number(pred["invoice_number"], truth["invoice_number"])
      },
      "issuer" => %{
        match: exact_issuer?,
        loose_match: loose_issuer?,
        hygiene_violations: introduced_hygiene,
        truth_hygiene_violations: truth_hygiene
      },
      "reason_for_payment" => %{
        null_match: blank?(pred["reason_for_payment"]) == blank?(truth["reason_for_payment"]),
        token_f1: reason_token_f1(pred["reason_for_payment"], truth["reason_for_payment"])
      }
    }
  end

  defp match_integer(a, b) when is_integer(a) and is_integer(b), do: a == b
  defp match_integer(_, _), do: false

  defp match_currency(a, b) when is_binary(a) and is_binary(b),
    do: String.upcase(String.trim(a)) == String.upcase(String.trim(b))

  defp match_currency(_, _), do: false

  defp match_trimmed(a, b) when is_binary(a) and is_binary(b),
    do: String.trim(a) == String.trim(b)

  defp match_trimmed(_, _), do: false

  defp match_invoice_number(a, b) do
    normalize_invoice_number(a) == normalize_invoice_number(b)
  end

  defp normalize_invoice_number(val) when is_binary(val) do
    case val |> String.trim() |> String.downcase() |> String.replace(~r/\s+/, " ") do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_invoice_number(_), do: nil

  defp drop_trailing_legal_suffixes(tokens) do
    tokens
    |> Enum.reverse()
    |> Enum.drop_while(&MapSet.member?(@legal_suffixes, &1))
    |> Enum.reverse()
  end

  defp tokenize_reason(text) when is_binary(text) do
    text
    |> String.downcase()
    |> then(&Regex.scan(~r/[\p{L}\p{N}]{2,}/u, &1))
    |> List.flatten()
    |> MapSet.new()
  end

  defp token_set_f1(pred_set, truth_set) do
    pred_size = MapSet.size(pred_set)
    truth_size = MapSet.size(truth_set)

    cond do
      pred_size == 0 and truth_size == 0 ->
        1.0

      pred_size == 0 or truth_size == 0 ->
        0.0

      true ->
        overlap = MapSet.intersection(pred_set, truth_set) |> MapSet.size()

        if overlap == 0,
          do: 0.0,
          else: Float.round(2.0 * overlap / (pred_size + truth_size), 4)
    end
  end

  defp blank?(nil), do: true
  defp blank?(val) when is_binary(val), do: String.trim(val) == ""
  defp blank?(_), do: false

  defp safe_rate(_num, 0), do: nil
  defp safe_rate(num, den), do: Float.round(num / den, 4)

  defp safe_avg([]), do: nil
  defp safe_avg(values), do: Float.round(Enum.sum(values) / length(values), 2)

  defp percentile([], _p), do: nil

  defp percentile(sorted, p) do
    idx =
      sorted
      |> length()
      |> Kernel.*(p)
      |> Float.ceil()
      |> trunc()
      |> max(1)
      |> min(length(sorted))

    Enum.at(sorted, idx - 1)
  end
end
