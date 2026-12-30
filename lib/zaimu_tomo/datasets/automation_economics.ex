defmodule ZaimuTomo.Datasets.AutomationEconomics do
  @moduledoc """
  End-to-end unit economics for invoice automation: computes **cost per correctly
  automated invoice** (`total_cost / TN`) across extraction, verification,
  retries, human review, and optional escaped-error penalties.

  Uses one canonical per-attempt accounting representation (`attempt_records`)
  across canonical records, exported eval slices, and sweep/benchmark scoring so
  retry tokens and recorded costs are never double-counted or dropped.

  Scope note: extraction attempts reflect persisted `processing_runs` and
  Langfuse observations; transient `OCRJob` retries that neither persisted a run
  nor emitted an observation under a persisted trace cannot be recovered from
  offline dataset files alone.

  All outputs are aggregate counts and USD amounts — never PII or invoice text.
  """

  alias ZaimuTomo.Datasets.CostModel

  @type economics :: %{
          invoice_count: non_neg_integer(),
          evaluated_count: non_neg_integer(),
          verification_failed_count: non_neg_integer(),
          correctly_automated_count: non_neg_integer(),
          correctly_automated_rate: float() | nil,
          human_reviewed_count: non_neg_integer(),
          human_review_rate: float() | nil,
          escaped_error_count: non_neg_integer(),
          escaped_error_rate: float() | nil,
          auto_approved_error_rate: float() | nil,
          extraction_attempts: non_neg_integer(),
          extraction_retries: non_neg_integer(),
          verification_attempts: non_neg_integer(),
          verification_retries: non_neg_integer(),
          extraction_cost: float(),
          verification_cost: float(),
          extraction_retry_cost: float(),
          verification_retry_cost: float(),
          retry_cost: float(),
          ai_cost: float(),
          human_review_cost: float(),
          escaped_error_cost: float(),
          total_cost: float(),
          ai_cost_per_invoice: float() | nil,
          cost_per_invoice: float() | nil,
          cost_per_correctly_automated: float() | nil,
          pricing_complete?: boolean(),
          cost_coverage: %{
            extraction_priced: non_neg_integer(),
            verification_priced: non_neg_integer(),
            total: non_neg_integer(),
            extraction_complete?: boolean(),
            verification_complete?: boolean(),
            pricing_complete?: boolean()
          }
        }

  @doc """
  Evaluates automation economics for a decision model at `threshold` over
  `samples` and optional `failed_samples` (eligible invoices where verification
  failed and fell back to human review).

  Human review cost reflects the actual work required: invoices with a real
  extraction error (`TP` or `verification_failed` when `has_error?: true`) incur
  `human_amend_cost`, while clean invoices (`FP` or `verification_failed` when
  `has_error?: false`) incur `human_review_cost`.

  ## Options

    * `:label` — benchmark entry label used for `model_pricing` lookup.
    * `:failed_samples` — list of eligible samples whose verification failed
      (defaults to `[]`).
  """
  @spec evaluate_decision([map()], float(), CostModel.config(), keyword()) :: economics()
  def evaluate_decision(samples, threshold, config, opts \\ [])
      when is_list(samples) and is_number(threshold) and is_map(config) and is_list(opts) do
    label = Keyword.get(opts, :label)
    failed_samples = Keyword.get(opts, :failed_samples, [])

    evaluated_acc =
      Enum.reduce(samples, empty_acc(), fn sample, acc ->
        flagged? = decision_flagged?(sample.field_probabilities, threshold)
        outcome = classify_outcome(sample.has_error?, flagged?)
        verif_meta = decision_verification_meta(sample)
        accumulate_invoice(acc, sample, outcome, verif_meta, config, label, :decision)
      end)

    final_acc =
      Enum.reduce(failed_samples, evaluated_acc, fn sample, acc ->
        verif_meta = decision_verification_meta(sample)

        accumulate_invoice(
          acc,
          sample,
          :verification_failed,
          verif_meta,
          config,
          label,
          :decision
        )
      end)

    finalize(final_acc)
  end

  @doc """
  Evaluates automation economics for the production LLM verifier baseline over
  `samples` (only samples that have a recorded `verifier_status`).
  """
  @spec evaluate_verifier_baseline([map()], CostModel.config(), keyword()) :: economics() | nil
  def evaluate_verifier_baseline(samples, config, opts \\ [])
      when is_list(samples) and is_map(config) and is_list(opts) do
    with_verifier = Enum.reject(samples, &is_nil(&1.verifier_flagged?))

    case with_verifier do
      [] ->
        nil

      rows ->
        label = Keyword.get(opts, :label, "prod_verifier")

        rows
        |> Enum.reduce(empty_acc(), fn sample, acc ->
          outcome = baseline_outcome(sample)
          verif_meta = Map.get(sample, :verifier_meta) || %{}
          accumulate_invoice(acc, sample, outcome, verif_meta, config, label, :verifier)
        end)
        |> finalize()
    end
  end

  @doc """
  Extracts canonical non-PII extraction cost, usage, and per-attempt accounting
  metadata from either a `canonical.jsonl` record or an exported `eval/*.jsonl`
  record.
  """
  @spec extract_extraction_meta(map()) :: map()
  def extract_extraction_meta(record) when is_map(record) do
    if Map.has_key?(record, "processing_runs") do
      canonical_extraction_meta(record)
    else
      eval_extraction_meta(record)
    end
  end

  @doc """
  Builds the non-PII `baseline_extraction` map written into exported
  `eval/*.jsonl` slices from the exact same accounting logic as
  `extract_extraction_meta/1`, so canonical and eval datasets never diverge.
  """
  @spec export_extraction_summary(map(), map() | nil) :: map() | nil
  def export_extraction_summary(_record, nil), do: nil

  def export_extraction_summary(record, latest_run) when is_map(record) and is_map(latest_run) do
    ext = latest_run["extraction"] || %{}
    meta = canonical_extraction_meta(record)

    %{
      "model" => meta.model,
      "backend" => ext["backend"],
      "prompt_version" => ext["prompt_version"],
      "attempts" => meta.attempts,
      "attempt_records" => meta.attempt_records,
      "usage" => ext["usage"],
      "cost" => ext["cost"],
      "latency_s" => ext["latency_s"]
    }
  end

  @doc "Extracts canonical non-PII verification attempt, usage, and cost metadata."
  @spec extract_verifier_meta(map() | nil) :: map()
  def extract_verifier_meta(verif) when is_map(verif) do
    default_attempts = if verif["error"] == "enqueue_failed", do: 0, else: 1
    attempts = non_neg_int(verif["attempts"], default_attempts)
    records = normalize_attempt_records(verif, attempts)

    %{
      model: verif["model"],
      status: verif["status"],
      attempts: attempts,
      invalid_outputs: non_neg_int(verif["invalid_outputs"], 0),
      attempt_records: records
    }
  end

  def extract_verifier_meta(_other), do: %{attempts: 0, attempt_records: []}

  @doc "Formats concise pricing coverage (extraction and verification) for CLI tables."
  @spec format_coverage(economics()) :: String.t()
  def format_coverage(%{cost_coverage: cov}) do
    "E:#{cov.extraction_priced}/#{cov.total} V:#{cov.verification_priced}/#{cov.total}"
  end

  @doc "Converts an `economics` map into a JSON-encodable string-key map."
  @spec to_json_map(economics() | nil) :: map() | nil
  def to_json_map(nil), do: nil

  def to_json_map(econ) when is_map(econ) do
    Map.new(econ, fn
      {:cost_coverage, cov} ->
        {"cost_coverage", Map.new(cov, fn {k, v} -> {Atom.to_string(k), v} end)}

      {k, v} when is_atom(k) ->
        {Atom.to_string(k), v}

      {k, v} ->
        {k, v}
    end)
  end

  # --- Internal accounting ---

  defp empty_acc do
    %{
      invoice_count: 0,
      evaluated_count: 0,
      verification_failed_count: 0,
      tp: 0,
      fn_count: 0,
      fp: 0,
      tn: 0,
      extraction_attempts: 0,
      extraction_retries: 0,
      verification_attempts: 0,
      verification_retries: 0,
      extraction_cost: 0.0,
      verification_cost: 0.0,
      extraction_retry_cost: 0.0,
      verification_retry_cost: 0.0,
      human_review_cost: 0.0,
      escaped_error_cost: 0.0,
      extraction_priced: 0,
      verification_priced: 0
    }
  end

  defp accumulate_invoice(acc, sample, outcome, verif_meta, config, label, role) do
    ext = extraction_costs(Map.get(sample, :extraction_meta) || %{}, config)
    verif = verification_costs(verif_meta, config, label, role)
    {human_cost, escaped_cost} = outcome_costs(outcome, sample.has_error?, config)

    acc
    |> bump_outcome(outcome)
    |> Map.update!(:invoice_count, &(&1 + 1))
    |> Map.update!(:extraction_attempts, &(&1 + ext.attempts))
    |> Map.update!(:extraction_retries, &(&1 + ext.retries))
    |> Map.update!(:verification_attempts, &(&1 + verif.attempts))
    |> Map.update!(:verification_retries, &(&1 + verif.retries))
    |> Map.update!(:extraction_cost, &(&1 + ext.initial_cost))
    |> Map.update!(:extraction_retry_cost, &(&1 + ext.retry_cost))
    |> Map.update!(:verification_cost, &(&1 + verif.initial_cost))
    |> Map.update!(:verification_retry_cost, &(&1 + verif.retry_cost))
    |> Map.update!(:human_review_cost, &(&1 + human_cost))
    |> Map.update!(:escaped_error_cost, &(&1 + escaped_cost))
    |> Map.update!(:extraction_priced, &(&1 + if(ext.priced?, do: 1, else: 0)))
    |> Map.update!(:verification_priced, &(&1 + if(verif.priced?, do: 1, else: 0)))
  end

  defp bump_outcome(acc, :tp),
    do: acc |> Map.update!(:evaluated_count, &(&1 + 1)) |> Map.update!(:tp, &(&1 + 1))

  defp bump_outcome(acc, :fn),
    do: acc |> Map.update!(:evaluated_count, &(&1 + 1)) |> Map.update!(:fn_count, &(&1 + 1))

  defp bump_outcome(acc, :fp),
    do: acc |> Map.update!(:evaluated_count, &(&1 + 1)) |> Map.update!(:fp, &(&1 + 1))

  defp bump_outcome(acc, :tn),
    do: acc |> Map.update!(:evaluated_count, &(&1 + 1)) |> Map.update!(:tn, &(&1 + 1))

  defp bump_outcome(acc, :verification_failed),
    do: Map.update!(acc, :verification_failed_count, &(&1 + 1))

  defp outcome_costs(:tp, _has_error?, config), do: {config.human_amend_cost, 0.0}
  defp outcome_costs(:fp, _has_error?, config), do: {config.human_review_cost, 0.0}
  defp outcome_costs(:verification_failed, true, config), do: {config.human_amend_cost, 0.0}
  defp outcome_costs(:verification_failed, false, config), do: {config.human_review_cost, 0.0}
  defp outcome_costs(:fn, _has_error?, config), do: {0.0, config.escaped_error_cost}
  defp outcome_costs(:tn, _has_error?, _config), do: {0.0, 0.0}

  defp finalize(acc) do
    n = acc.invoice_count
    auto = acc.tn
    reviewed = acc.tp + acc.fp + acc.verification_failed_count
    escaped = acc.fn_count
    auto_approved = acc.tn + acc.fn_count
    retry_cost = acc.extraction_retry_cost + acc.verification_retry_cost
    ai_cost = acc.extraction_cost + acc.verification_cost + retry_cost
    total_cost = ai_cost + acc.human_review_cost + acc.escaped_error_cost

    ext_complete? = acc.extraction_priced == n
    verif_complete? = acc.verification_priced == n
    pricing_complete? = verif_complete? and (ext_complete? or acc.extraction_priced == 0)

    cpa =
      if pricing_complete? and auto > 0 do
        round_usd(total_cost / auto)
      else
        nil
      end

    %{
      invoice_count: n,
      evaluated_count: acc.evaluated_count,
      verification_failed_count: acc.verification_failed_count,
      correctly_automated_count: auto,
      correctly_automated_rate: safe_div(auto, n),
      human_reviewed_count: reviewed,
      human_review_rate: safe_div(reviewed, n),
      escaped_error_count: escaped,
      escaped_error_rate: safe_div(escaped, n),
      auto_approved_error_rate: safe_div(escaped, auto_approved),
      extraction_attempts: acc.extraction_attempts,
      extraction_retries: acc.extraction_retries,
      verification_attempts: acc.verification_attempts,
      verification_retries: acc.verification_retries,
      extraction_cost: round_usd(acc.extraction_cost),
      verification_cost: round_usd(acc.verification_cost),
      extraction_retry_cost: round_usd(acc.extraction_retry_cost),
      verification_retry_cost: round_usd(acc.verification_retry_cost),
      retry_cost: round_usd(retry_cost),
      ai_cost: round_usd(ai_cost),
      human_review_cost: round_usd(acc.human_review_cost),
      escaped_error_cost: round_usd(acc.escaped_error_cost),
      total_cost: round_usd(total_cost),
      ai_cost_per_invoice: round_opt(safe_div(ai_cost, n)),
      cost_per_invoice: round_opt(safe_div(total_cost, n)),
      cost_per_correctly_automated: cpa,
      pricing_complete?: pricing_complete?,
      cost_coverage: %{
        extraction_priced: acc.extraction_priced,
        verification_priced: acc.verification_priced,
        total: n,
        extraction_complete?: ext_complete?,
        verification_complete?: verif_complete?,
        pricing_complete?: pricing_complete?
      }
    }
  end

  # --- Stage cost resolution ---

  defp extraction_costs(meta, config) do
    page_count = positive_int(Map.get(meta, :page_count), 1)
    attempts = non_neg_int(Map.get(meta, :attempts), 1)
    retries = max(attempts - 1, 0)
    records = attempt_records_for(meta, attempts)
    ocr_unit = page_count * config.ocr_cost_per_page

    stage_opts = %{
      price_keys: CostModel.model_price_keys(["extractor", Map.get(meta, :model)]),
      fallback_in_1m: config.extraction_input_cost_per_1m,
      fallback_out_1m: config.extraction_output_cost_per_1m,
      fallback_per_call: config.extraction_cost,
      retry_override: config.extraction_retry_cost
    }

    {llm_initial, llm_retry, llm_priced?} =
      CostModel.resolve_attempts_cost(records, stage_opts, config)

    initial_ocr = if attempts >= 1, do: ocr_unit, else: 0.0
    retry_ocr = retries * ocr_unit

    %{
      attempts: attempts,
      retries: retries,
      initial_cost: llm_initial + initial_ocr,
      retry_cost: llm_retry + retry_ocr,
      priced?: llm_priced?
    }
  end

  defp verification_costs(meta, config, label, role) do
    attempts = non_neg_int(Map.get(meta, :attempts), 1)
    retries = max(attempts - 1, 0)
    records = attempt_records_for(meta, attempts)
    model = Map.get(meta, :model)
    provider = Map.get(meta, :provider)
    role_keys = if role == :verifier, do: ["prod_verifier", "verifier"], else: []
    provider_model = if is_binary(provider) and is_binary(model), do: "#{provider}:#{model}"

    stage_opts = %{
      price_keys: CostModel.model_price_keys([label, provider_model, model] ++ role_keys),
      fallback_in_1m: config.verification_input_cost_per_1m,
      fallback_out_1m: config.verification_output_cost_per_1m,
      fallback_per_call: config.verification_cost,
      retry_override: nil
    }

    {initial_cost, retry_cost, priced?} =
      CostModel.resolve_attempts_cost(records, stage_opts, config)

    %{
      attempts: attempts,
      retries: retries,
      initial_cost: initial_cost,
      retry_cost: retry_cost,
      priced?: priced?
    }
  end

  defp attempt_records_for(meta, attempts) do
    case Map.get(meta, :attempt_records) do
      list when is_list(list) -> pad_attempts(list, attempts)
      _other -> pad_attempts([], attempts)
    end
  end

  # --- Canonical attempt normalization (shared by canonical, eval, and shadows) ---

  defp decision_verification_meta(sample) do
    shadow = Map.get(sample, :shadow) || %{}
    default_attempts = if shadow["error"] == "enqueue_failed", do: 0, else: 1
    attempts = non_neg_int(shadow["attempts"], default_attempts)

    %{
      model: shadow["model"] || Map.get(sample, :jev_model),
      provider: shadow["provider"],
      attempts: attempts,
      attempt_records: normalize_attempt_records(shadow, attempts)
    }
  end

  defp canonical_extraction_meta(record) do
    runs = record["processing_runs"] || []
    page_count = positive_int(get_in(record, ["document", "page_count"]), ocr_page_count(record))

    case last_success_index(runs) do
      nil ->
        %{
          model: nil,
          page_count: page_count,
          attempts: length(runs),
          attempt_records: Enum.flat_map(runs, &run_extraction_attempt_records/1)
        }

      idx ->
        relevant_runs = Enum.slice(runs, 0..idx)
        latest = Enum.at(runs, idx)
        attempt_records = Enum.flat_map(relevant_runs, &run_extraction_attempt_records/1)

        %{
          model: get_in(latest, ["extraction", "model"]),
          page_count: page_count,
          attempts: length(attempt_records),
          attempt_records: attempt_records
        }
    end
  end

  defp run_extraction_attempt_records(run) when is_map(run) do
    ext = run["extraction"] || %{}
    attempts = non_neg_int(ext["attempts"], 1)
    normalize_attempt_records(ext, attempts)
  end

  defp run_extraction_attempt_records(_other), do: [empty_attempt()]

  defp eval_extraction_meta(record) do
    ext = record["baseline_extraction"] || %{}
    page_count = positive_int(record["page_count"] || ext["page_count"], 1)
    attempts = non_neg_int(ext["attempts"], 1)

    %{
      model: ext["model"],
      page_count: page_count,
      attempts: attempts,
      attempt_records: normalize_attempt_records(ext, attempts)
    }
  end

  defp normalize_attempt_records(_map, 0), do: []

  defp normalize_attempt_records(%{"attempt_records" => records}, attempts)
       when is_list(records) do
    records
    |> Enum.map(&normalize_single_attempt/1)
    |> pad_attempts(attempts)
  end

  defp normalize_attempt_records(map, 1) when is_map(map) do
    cost =
      numeric_non_neg(map["initial_cost"]) || numeric_non_neg(map["cost"]) ||
        CostModel.usage_cost(map["usage"])

    usage = normalize_usage(map["initial_usage"] || map["usage"])
    [%{"cost" => cost, "usage" => usage}]
  end

  defp normalize_attempt_records(map, attempts) when is_map(map) and attempts > 1 do
    has_split? =
      Enum.any?(~w(initial_cost retry_cost initial_usage retry_usage), &Map.has_key?(map, &1))

    if has_split? do
      initial = %{
        "cost" => numeric_non_neg(map["initial_cost"]),
        "usage" => normalize_usage(map["initial_usage"])
      }

      retry_cost = numeric_non_neg(map["retry_cost"])
      retry_usage = normalize_usage(map["retry_usage"])
      retries = build_split_retries(attempts - 1, retry_cost, retry_usage)
      [initial | retries]
    else
      # Single observed call out of multiple attempts: preserve that call without
      # multiplying an unobserved charge across retries.
      observed = %{
        "cost" => numeric_non_neg(map["cost"]) || CostModel.usage_cost(map["usage"]),
        "usage" => normalize_usage(map["usage"])
      }

      pad_attempts([observed], attempts)
    end
  end

  defp normalize_attempt_records(_other, attempts), do: pad_attempts([], attempts)

  defp build_split_retries(1, retry_cost, retry_usage),
    do: [%{"cost" => retry_cost, "usage" => retry_usage}]

  defp build_split_retries(retry_count, retry_cost, retry_usage) when retry_count > 1 do
    first = %{"cost" => retry_cost, "usage" => retry_usage}

    filler = %{
      "cost" => if(is_number(retry_cost), do: 0.0),
      "usage" => if(is_map(retry_usage), do: %{"input_tokens" => 0.0, "output_tokens" => 0.0})
    }

    [first | List.duplicate(filler, retry_count - 1)]
  end

  defp normalize_single_attempt(attempt) when is_map(attempt) do
    raw_usage = attempt["usage"]
    usage = normalize_usage(raw_usage)
    cost = numeric_non_neg(attempt["cost"]) || CostModel.usage_cost(raw_usage)
    %{"cost" => cost, "usage" => usage}
  end

  defp normalize_single_attempt(_other), do: empty_attempt()

  defp normalize_usage(usage) when is_map(usage) do
    case CostModel.extract_tokens(usage) do
      {in_tok, out_tok} -> %{"input_tokens" => in_tok, "output_tokens" => out_tok}
      nil -> nil
    end
  end

  defp normalize_usage(_other), do: nil

  defp pad_attempts(list, target) when length(list) >= target, do: Enum.take(list, target)

  defp pad_attempts(list, target) do
    list ++ List.duplicate(empty_attempt(), target - length(list))
  end

  defp empty_attempt, do: %{"cost" => nil, "usage" => nil}

  defp decision_flagged?(probabilities, threshold) when is_map(probabilities) do
    Enum.any?(probabilities, fn {_field, prob} -> prob >= threshold end)
  end

  defp classify_outcome(true, true), do: :tp
  defp classify_outcome(true, false), do: :fn
  defp classify_outcome(false, true), do: :fp
  defp classify_outcome(false, false), do: :tn

  defp baseline_outcome(%{verifier_status: "verification_failed"}), do: :verification_failed
  defp baseline_outcome(sample), do: classify_outcome(sample.has_error?, sample.verifier_flagged?)

  defp ocr_page_count(record) do
    case get_in(record, ["inputs", "ocr", "pages"]) do
      pages when is_list(pages) and pages != [] -> length(pages)
      _ -> 1
    end
  end

  defp last_success_index(runs) do
    runs
    |> Enum.with_index()
    |> Enum.filter(fn {run, _idx} -> is_map(run) and run["status"] == "success" end)
    |> List.last()
    |> case do
      {_run, idx} -> idx
      nil -> nil
    end
  end

  defp positive_int(val, _default) when is_integer(val) and val >= 1, do: val
  defp positive_int(_val, default), do: default

  defp non_neg_int(val, _default) when is_integer(val) and val >= 0, do: val
  defp non_neg_int(_val, default), do: default

  defp numeric_non_neg(val) when is_number(val) and val >= 0, do: val / 1
  defp numeric_non_neg(_val), do: nil

  defp safe_div(_num, 0), do: nil
  defp safe_div(num, denom), do: num / denom

  defp round_usd(val) when is_float(val), do: Float.round(val, 6)
  defp round_usd(val) when is_integer(val), do: Float.round(val / 1, 6)

  defp round_opt(nil), do: nil
  defp round_opt(val), do: round_usd(val)
end
