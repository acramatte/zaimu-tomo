defmodule ZaimuTomo.Datasets.DecisionBenchmark do
  @moduledoc """
  Multi-model decision verification comparator with leak-free threshold tuning.

  Compares saved replay JSONL files (`--compare Label=path` or
  `Label@0.55=path`) or executes live spec runs (`--specs provider:model@mode`)
  across TypeSafe Jev, Cloudflare Clef-2, Google Gemini Decision 2, OpenRouter,
  and OpenAI Decisions.

  To avoid optimistic threshold selection on the held-out evaluation split,
  candidate thresholds are calibrated for best F2 on `train+validation` (unless
  pinned explicitly with `@threshold`), and `train+validation`, held-out `test`,
  and `combined` metrics are all reported at that single locked threshold
  alongside the production LLM verifier baseline and operational telemetry.
  """

  alias ZaimuTomo.Datasets.JevThresholdSweep
  alias ZaimuTomo.DecisionClient
  alias ZaimuTomo.DecisionSpec

  @default_tune_splits ["train", "validation"]
  @default_eval_splits ["test"]

  @type parsed_spec :: %{
          provider: DecisionClient.provider(),
          model: String.t(),
          input_mode: DecisionSpec.input_mode(),
          label: String.t()
        }

  @type compare_entry :: %{
          required(:label) => String.t(),
          optional(:path) => String.t(),
          optional(:records) => [map()],
          optional(:pinned_threshold) => float() | nil,
          optional(:threshold) => float() | nil,
          optional(:replay_summary) => map() | nil,
          optional(:provider) => String.t() | nil,
          optional(:model) => String.t() | nil,
          optional(:input_mode) => String.t() | nil
        }

  @doc """
  Compares saved replay JSONL files or pre-loaded compare entry maps.
  """
  @spec compare([String.t() | map()], keyword()) :: {:ok, map()} | {:error, term()}
  def compare(entries, opts \\ [])
  def compare([], _opts), do: {:error, :empty_compare_entries}

  def compare(entries, opts) when is_list(entries) and is_list(opts) do
    with {:ok, parsed_entries} <- parse_compare_entries(entries) do
      compare_entries(parsed_entries, opts)
    end
  end

  @doc """
  Evaluates parsed compare entries (each providing `:label` and `:path` or `:records`).
  """
  @spec compare_entries([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def compare_entries(entries, opts \\ [])
  def compare_entries([], _opts), do: {:error, :empty_compare_entries}

  def compare_entries(entries, opts) when is_list(entries) and is_list(opts) do
    with {:ok, tune_splits} <-
           normalize_split_opt(Keyword.get(opts, :tune_splits), @default_tune_splits),
         {:ok, eval_splits} <-
           normalize_split_opt(Keyword.get(opts, :eval_splits), @default_eval_splits),
         {:ok, evaluated} <- evaluate_all_entries(entries, tune_splits, eval_splits, opts) do
      report = build_comparison_report(evaluated, tune_splits, eval_splits, opts)

      with :ok <- maybe_write_json(Keyword.get(opts, :output_json), report) do
        {:ok, report}
      end
    end
  end

  @doc """
  Replays a dataset across a list of `provider:model[@input_mode]` specs and
  compares all resulting runs with leak-free threshold calibration.
  """
  @spec run_specs([String.t() | map()], keyword()) :: {:ok, map()} | {:error, term()}
  def run_specs(raw_specs, opts \\ [])
  def run_specs([], _opts), do: {:error, :empty_specs}

  def run_specs(raw_specs, opts) when is_list(raw_specs) and is_list(opts) do
    with {:ok, specs} <- parse_specs(raw_specs),
         :ok <- validate_specs_for_run(specs, opts),
         {:ok, source_label, records} <- load_benchmark_records(opts),
         {:ok, entries, cleanup_dir} <- execute_spec_runs(specs, records, opts) do
      try do
        compare_entries(entries, Keyword.put_new(opts, :source, source_label))
      after
        cleanup_temp_dir(cleanup_dir)
      end
    end
  end

  @doc """
  Parses a model benchmark spec (`"provider:model"` or `"provider:model@input_mode"`).
  """
  @spec parse_spec(String.t() | map()) :: {:ok, parsed_spec()} | {:error, term()}
  def parse_spec(%{provider: provider, model: model} = spec) do
    with {:ok, norm_provider} <- DecisionClient.normalize_provider(provider),
         {:ok, norm_mode} <- DecisionSpec.normalize_input_mode(Map.get(spec, :input_mode)),
         :ok <- ensure_supported_mode(norm_provider, norm_mode),
         {:ok, model_id} <- resolve_spec_model(norm_provider, model) do
      {:ok,
       %{
         provider: norm_provider,
         model: model_id,
         input_mode: norm_mode,
         label: Map.get(spec, :label) || default_spec_label(norm_provider, model_id, norm_mode)
       }}
    end
  end

  def parse_spec(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      {:error, {:invalid_spec, raw}}
    else
      parse_spec_string(trimmed, raw)
    end
  end

  def parse_spec(other), do: {:error, {:invalid_spec, other}}

  @doc """
  Formats a benchmark comparison report as Markdown tables for CLI or PR review.
  """
  @spec format_report(map()) :: String.t()
  def format_report(report) when is_map(report) do
    sections = [
      format_header(report),
      format_metrics_section(
        "Held-Out Test Leaderboard",
        report.entries,
        :test,
        report.verifier_baseline
      ),
      format_metrics_section(
        "Train + Validation Calibration",
        report.entries,
        :tune,
        report.tune_verifier_baseline
      ),
      format_metrics_section(
        "Combined Dataset (All Splits)",
        report.entries,
        :combined,
        report.combined_verifier_baseline
      ),
      format_operational_section(report.entries)
    ]

    sections
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  @doc """
  Converts a benchmark comparison report into a JSON-encodable map with string keys.
  """
  @spec to_json_map(map()) :: map()
  def to_json_map(report) when is_map(report) do
    %{
      "source" => report.source,
      "tune_splits" => report.tune_splits,
      "eval_splits" => report.eval_splits,
      "leaderboard_split" => Atom.to_string(report.leaderboard_split),
      "verifier_baseline" => serialize_metrics_slice(report.verifier_baseline),
      "tune_verifier_baseline" => serialize_metrics_slice(report.tune_verifier_baseline),
      "combined_verifier_baseline" => serialize_metrics_slice(report.combined_verifier_baseline),
      "entries" => Enum.map(report.entries, &serialize_entry/1)
    }
  end

  # --- Spec & Compare Entry Parsing ---

  defp parse_specs(raw_specs) do
    with {:ok, specs} <- map_while_ok(raw_specs, &parse_spec/1) do
      {:ok, disambiguate_spec_labels(specs)}
    end
  end

  defp parse_spec_string(trimmed, raw) do
    case String.split(trimmed, ":", parts: 2) do
      [provider_part, model_and_mode] ->
        with {:ok, provider} <- DecisionClient.normalize_provider(provider_part),
             {:ok, model_str, mode} <- split_model_and_mode(model_and_mode, raw),
             :ok <- ensure_supported_mode(provider, mode),
             {:ok, model_id} <- resolve_spec_model(provider, model_str) do
          {:ok,
           %{
             provider: provider,
             model: model_id,
             input_mode: mode,
             label: default_spec_label(provider, model_id, mode)
           }}
        end

      [bare_provider_and_mode] ->
        with {:ok, provider_str, mode} <-
               split_bare_provider_and_mode(bare_provider_and_mode, raw),
             {:ok, provider} <- DecisionClient.normalize_provider(provider_str),
             :ok <- ensure_supported_mode(provider, mode) do
          model_id = DecisionClient.default_model(provider)

          {:ok,
           %{
             provider: provider,
             model: model_id,
             input_mode: mode,
             label: default_spec_label(provider, model_id, mode)
           }}
        end
    end
  end

  defp split_model_and_mode(value, raw) do
    case Regex.run(~r/\A(.+)@([^@\/]+)\z/, value) do
      [_, model_part, mode_part] ->
        normalize_split_model_mode(model_part, mode_part, raw)

      nil ->
        trimmed = String.trim(value)
        if trimmed == "", do: {:error, {:invalid_spec, raw}}, else: {:ok, trimmed, :ocr}
    end
  end

  defp normalize_split_model_mode(model_part, mode_part, raw) do
    trimmed_model = String.trim(model_part)

    if trimmed_model == "" do
      {:error, {:invalid_spec, raw}}
    else
      with {:ok, mode} <- DecisionSpec.normalize_input_mode(mode_part) do
        {:ok, trimmed_model, mode}
      end
    end
  end

  defp split_bare_provider_and_mode(value, raw) do
    case String.split(value, "@", parts: 2) do
      [provider_str] ->
        {:ok, provider_str, :ocr}

      [provider_str, mode_part] when provider_str != "" ->
        with {:ok, mode} <- DecisionSpec.normalize_input_mode(mode_part) do
          {:ok, provider_str, mode}
        end

      _other ->
        {:error, {:invalid_spec, raw}}
    end
  end

  defp ensure_supported_mode(provider, mode) do
    if mode in DecisionClient.supported_input_modes(provider) do
      :ok
    else
      {:error, {:unsupported_input_mode, provider, mode}}
    end
  end

  defp resolve_spec_model(_provider, model) when is_binary(model) do
    trimmed = String.trim(model)
    if trimmed == "", do: {:error, :invalid_model}, else: {:ok, trimmed}
  end

  defp resolve_spec_model(provider, nil), do: {:ok, DecisionClient.default_model(provider)}
  defp resolve_spec_model(_provider, _other), do: {:error, :invalid_model}

  defp default_spec_label(provider, model, :ocr), do: "#{provider}:#{model}"
  defp default_spec_label(provider, model, mode), do: "#{provider}:#{model}@#{mode}"

  defp disambiguate_spec_labels(specs) do
    counts = Enum.frequencies_by(specs, fn s -> {s.provider, s.model} end)

    Enum.map(specs, fn spec ->
      if spec.input_mode == :ocr and Map.get(counts, {spec.provider, spec.model}, 0) > 1 do
        %{spec | label: "#{spec.provider}:#{spec.model}@ocr"}
      else
        spec
      end
    end)
  end

  defp parse_compare_entries(entries) do
    map_while_ok(entries, &parse_compare_entry/1)
  end

  defp parse_compare_entry(entry) when is_map(entry) do
    label = Map.get(entry, :label) || Map.get(entry, "label")

    pinned =
      Map.get(entry, :pinned_threshold) || Map.get(entry, :threshold) ||
        Map.get(entry, "threshold")

    with {:ok, valid_label} <- require_label(label, entry),
         {:ok, valid_pinned} <- parse_pinned_threshold(pinned, entry) do
      {:ok, Map.merge(entry, %{label: valid_label, pinned_threshold: valid_pinned})}
    end
  end

  defp parse_compare_entry(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    case String.split(trimmed, "=", parts: 2) do
      [label_part, path_part] ->
        path = String.trim(path_part)

        with true <- path != "",
             {:ok, label, pinned} <- parse_label_and_threshold(label_part, raw) do
          {:ok, %{label: label, path: path, pinned_threshold: pinned}}
        else
          false -> {:error, {:invalid_compare_entry, raw}}
          {:error, reason} -> {:error, reason}
        end

      [path_only] when path_only != "" ->
        label = path_only |> Path.basename() |> Path.rootname()
        {:ok, %{label: label, path: path_only, pinned_threshold: nil}}

      _other ->
        {:error, {:invalid_compare_entry, raw}}
    end
  end

  defp parse_compare_entry(other), do: {:error, {:invalid_compare_entry, other}}

  defp parse_label_and_threshold(label_part, raw) do
    case Regex.run(~r/\A(.+)@([^@]+)\z/, label_part) do
      [_, name, thresh_str] ->
        trimmed_name = String.trim(name)

        with true <- trimmed_name != "",
             {:ok, thresh} <- parse_threshold_string(thresh_str, raw) do
          {:ok, trimmed_name, thresh}
        else
          _ -> {:error, {:invalid_compare_entry, raw}}
        end

      nil ->
        trimmed_name = String.trim(label_part)

        if trimmed_name == "",
          do: {:error, {:invalid_compare_entry, raw}},
          else: {:ok, trimmed_name, nil}
    end
  end

  defp parse_pinned_threshold(nil, _entry), do: {:ok, nil}

  defp parse_pinned_threshold(val, _entry) when is_number(val) and val >= 0 and val <= 1,
    do: {:ok, val / 1}

  defp parse_pinned_threshold(val, entry) when is_binary(val),
    do: parse_threshold_string(val, entry)

  defp parse_pinned_threshold(_val, entry), do: {:error, {:invalid_compare_entry, entry}}

  defp parse_threshold_string(str, context) do
    case Float.parse(String.trim(str)) do
      {val, ""} when val >= 0.0 and val <= 1.0 -> {:ok, val}
      _other -> {:error, {:invalid_compare_entry, context}}
    end
  end

  defp require_label(label, _context) when is_binary(label) do
    trimmed = String.trim(label)
    if trimmed == "", do: {:error, :missing_label}, else: {:ok, trimmed}
  end

  defp require_label(_other, context), do: {:error, {:invalid_compare_entry, context}}

  # --- Live Spec Execution ---

  defp validate_specs_for_run(specs, opts) do
    skip_client_validation? =
      is_function(Keyword.get(opts, :replay_fun), 3) or
        is_function(Keyword.get(opts, :replay_fun), 4)

    with :ok <- validate_spec_configs(specs, skip_client_validation?, opts),
         :ok <- validate_specs_document_source(specs, opts) do
      validate_save_dir(Keyword.get(opts, :save_dir))
    end
  end

  defp validate_spec_configs(_specs, true, _opts), do: :ok

  defp validate_spec_configs(specs, false, opts) do
    Enum.reduce_while(specs, :ok, fn spec, :ok ->
      client_opts = build_spec_client_opts(spec, opts)

      case DecisionClient.validate_config(spec.provider, client_opts) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:spec_config_invalid, spec.label, reason}}}
      end
    end)
  end

  defp validate_specs_document_source(specs, opts) do
    needs_docs? = Enum.any?(specs, &(&1.input_mode != :ocr))

    if needs_docs? do
      check_document_source_opts(opts)
    else
      :ok
    end
  end

  defp check_document_source_opts(opts) do
    dir = Keyword.get(opts, :documents_dir)
    from_s3 = Keyword.get(opts, :documents_from_s3, false) == true

    cond do
      is_binary(dir) and String.trim(dir) != "" ->
        if File.dir?(dir), do: :ok, else: {:error, {:documents_dir_not_found, dir}}

      from_s3 ->
        :ok

      true ->
        {:error, :missing_document_source}
    end
  end

  defp validate_save_dir(nil), do: :ok

  defp validate_save_dir(dir) when is_binary(dir) do
    if String.trim(dir) == "", do: {:error, {:invalid_save_dir, dir}}, else: File.mkdir_p(dir)
  end

  defp validate_save_dir(other), do: {:error, {:invalid_save_dir, other}}

  defp load_benchmark_records(opts) do
    case Keyword.get(opts, :records) do
      records when is_list(records) ->
        {:ok, Keyword.get(opts, :source, "in-memory"), records}

      nil ->
        JevThresholdSweep.load_source_records(opts)
    end
  end

  defp execute_spec_runs(specs, records, opts) do
    {dir, cleanup_dir} = resolve_replay_dir(Keyword.get(opts, :save_dir))

    with :ok <- File.mkdir_p(dir),
         {:ok, entries} <- run_each_spec(specs, records, dir, opts) do
      {:ok, entries, cleanup_dir}
    else
      {:error, reason} ->
        cleanup_temp_dir(cleanup_dir)
        {:error, reason}
    end
  end

  defp resolve_replay_dir(nil) do
    tmp =
      Path.join(System.tmp_dir!(), "zaimu_decision_bench_#{System.unique_integer([:positive])}")

    {tmp, tmp}
  end

  defp resolve_replay_dir(save_dir), do: {save_dir, nil}

  defp cleanup_temp_dir(nil), do: :ok
  defp cleanup_temp_dir(dir), do: File.rm_rf(dir)

  defp run_each_spec(specs, records, save_dir, opts) do
    map_while_ok(specs, fn spec ->
      save_path = Path.join(save_dir, safe_spec_filename(spec))
      sweep_opts = build_spec_sweep_opts(spec, save_path, opts)

      with {:ok, report} <- JevThresholdSweep.evaluate_records(records, sweep_opts),
           {:ok, replayed_records} <- read_jsonl(save_path) do
        {:ok,
         %{
           label: spec.label,
           path: save_path,
           records: replayed_records,
           pinned_threshold: nil,
           replay_summary: report.replay,
           provider: Atom.to_string(spec.provider),
           model: spec.model,
           input_mode: Atom.to_string(spec.input_mode)
         }}
      end
    end)
  end

  defp build_spec_client_opts(spec, opts) do
    [provider: spec.provider, model: spec.model, input_mode: spec.input_mode]
    |> copy_opt(opts, :api_key)
    |> copy_opt(opts, :base_url)
    |> copy_opt(opts, :zdr)
    |> copy_opt(opts, :image_resolution)
    |> copy_opt(opts, :review_threshold)
    |> copy_opt(opts, :receive_timeout)
    |> copy_opt(opts, :total_timeout)
    |> copy_opt(opts, :max_retries)
    |> copy_opt(opts, :req_http_options)
  end

  defp build_spec_sweep_opts(spec, save_path, opts) do
    replay_fun = wrap_replay_fun(Keyword.get(opts, :replay_fun), spec)

    base = [
      replay: true,
      provider: spec.provider,
      model: spec.model,
      input_mode: spec.input_mode,
      save_replay: save_path,
      source: spec.label
    ]

    [
      :splits,
      :thresholds,
      :focus_threshold,
      :case_limit,
      :concurrency,
      :documents_dir,
      :documents_from_s3,
      :image_resolution,
      :include_ocr_unfaithful,
      :api_key,
      :base_url,
      :zdr,
      :review_threshold,
      :receive_timeout,
      :total_timeout,
      :max_retries,
      :req_http_options
    ]
    |> Enum.reduce(base, &copy_opt(&2, opts, &1))
    |> maybe_put_opt(:replay_fun, replay_fun)
  end

  defp wrap_replay_fun(fun, spec) when is_function(fun, 4) do
    fn input_arg, candidate, currency_hint ->
      fun.(spec, input_arg, candidate, currency_hint)
    end
  end

  defp wrap_replay_fun(fun, _spec) when is_function(fun, 3), do: fun
  defp wrap_replay_fun(_other, _spec), do: nil

  defp copy_opt(acc, opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, val} when not is_nil(val) -> Keyword.put(acc, key, val)
      _other -> acc
    end
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp safe_spec_filename(spec) do
    slug =
      "#{spec.provider}_#{spec.model}_#{spec.input_mode}"
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9._-]+/, "_")
      |> String.trim("_")

    slug <> ".jsonl"
  end

  # --- Entry Evaluation (Leak-Free Tuning + Split Evaluation) ---

  defp evaluate_all_entries(entries, tune_splits, eval_splits, opts) do
    map_while_ok(entries, &evaluate_entry(&1, tune_splits, eval_splits, opts))
  end

  defp evaluate_entry(entry, tune_splits, eval_splits, opts) do
    with {:ok, records} <- load_entry_records(entry),
         {:ok, tune_report} <- run_slice_sweep(records, tune_splits, nil, opts),
         {:ok, pre_combined_report} <- run_slice_sweep(records, :all, nil, opts) do
      {locked_threshold, threshold_source} =
        choose_locked_threshold(entry, tune_report, pre_combined_report, opts)

      with {:ok, tune_locked} <- run_slice_sweep(records, tune_splits, locked_threshold, opts),
           {:ok, test_locked} <- run_slice_sweep(records, eval_splits, locked_threshold, opts),
           {:ok, combined_locked} <- run_slice_sweep(records, :all, locked_threshold, opts) do
        {:ok,
         %{
           label: entry.label,
           path: Map.get(entry, :path),
           locked_threshold: locked_threshold,
           threshold_source: threshold_source,
           models: resolved_list(combined_locked.models, Map.get(entry, :model)),
           providers: extract_shadow_values(records, "provider", Map.get(entry, :provider)),
           input_modes: extract_shadow_values(records, "input_mode", Map.get(entry, :input_mode)),
           prompt_versions: combined_locked.prompt_versions,
           tune: build_slice_metrics(tune_locked, locked_threshold),
           test: build_slice_metrics(test_locked, locked_threshold),
           combined: build_slice_metrics(combined_locked, locked_threshold),
           operational: build_operational_metrics(records, combined_locked, entry, opts)
         }}
      end
    end
  end

  defp load_entry_records(%{records: records}) when is_list(records), do: {:ok, records}
  defp load_entry_records(%{path: path}) when is_binary(path), do: read_jsonl(path)
  defp load_entry_records(other), do: {:error, {:missing_entry_source, other}}

  defp read_jsonl(path) do
    case File.read(path) do
      {:ok, content} ->
        decode_jsonl_lines(content, path)

      {:error, reason} ->
        {:error, {:read_failed, path, reason}}
    end
  end

  defp decode_jsonl_lines(content, path) do
    content
    |> String.split("\n", trim: true)
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {line, line_no}, {:ok, acc} ->
      case Jason.decode(line) do
        {:ok, map} when is_map(map) -> {:cont, {:ok, [map | acc]}}
        {:ok, _other} -> {:halt, {:error, {:invalid_jsonl_line, path, line_no}}}
        {:error, reason} -> {:halt, {:error, {:invalid_jsonl_line, path, line_no, reason}}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      error -> error
    end
  end

  defp run_slice_sweep(records, splits, focus_threshold, opts) do
    thresholds = Keyword.get(opts, :thresholds) || JevThresholdSweep.default_thresholds()

    sweep_opts =
      [
        splits: splits,
        thresholds: thresholds,
        replay: false,
        case_limit: Keyword.get(opts, :case_limit, 0),
        include_ocr_unfaithful: Keyword.get(opts, :include_ocr_unfaithful, false)
      ]
      |> maybe_put_opt(:prompt_version, Keyword.get(opts, :prompt_version))
      |> maybe_put_opt(:focus_threshold, focus_threshold)

    case JevThresholdSweep.evaluate_records(records, sweep_opts) do
      {:ok, report} ->
        {:ok, report}

      {:error, {:prompt_version_not_found, _filter, _avail}} ->
        empty_slice_sweep(records, splits, focus_threshold, thresholds)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp empty_slice_sweep(records, splits, focus_threshold, thresholds) do
    {:ok,
     %{
       total_records: length(records),
       evaluated_count: 0,
       positive_count: 0,
       negative_count: 0,
       splits_filter: splits,
       models: [],
       prompt_versions: [],
       thresholds: Enum.map(thresholds, &zero_threshold_row/1),
       verifier_baseline: nil,
       recommended_threshold: nil,
       focus_threshold: focus_threshold
     }}
  end

  defp zero_threshold_row(threshold) do
    %{
      threshold: threshold,
      tp: 0,
      fn_count: 0,
      fp: 0,
      tn: 0,
      recall: nil,
      precision: nil,
      fpr: nil,
      f1: nil,
      f2: nil,
      review_rate: nil
    }
  end

  defp choose_locked_threshold(%{pinned_threshold: pinned}, _tune, _combined, _opts)
       when is_number(pinned) do
    {pinned / 1, :pinned}
  end

  defp choose_locked_threshold(_entry, tune_report, combined_report, opts) do
    cond do
      tune_report.evaluated_count > 0 and tune_report.positive_count > 0 and
          is_number(tune_report.recommended_threshold) ->
        {tune_report.recommended_threshold, :train_validation}

      is_number(combined_report.recommended_threshold) ->
        {combined_report.recommended_threshold, :in_sample_fallback}

      true ->
        fallback = Keyword.get(opts, :focus_threshold) || 0.5
        {fallback, :default_fallback}
    end
  end

  defp build_slice_metrics(%{evaluated_count: 0}, _threshold) do
    %{
      evaluated_count: 0,
      positive_count: 0,
      negative_count: 0,
      tp: 0,
      fn_count: 0,
      fp: 0,
      tn: 0,
      recall: nil,
      precision: nil,
      fpr: nil,
      f1: nil,
      f2: nil,
      review_rate: nil,
      verifier_baseline: nil
    }
  end

  defp build_slice_metrics(report, threshold) do
    row = find_threshold_row(report.thresholds, threshold)

    %{
      evaluated_count: report.evaluated_count,
      positive_count: report.positive_count,
      negative_count: report.negative_count,
      tp: row.tp,
      fn_count: row.fn_count,
      fp: row.fp,
      tn: row.tn,
      recall: row.recall,
      precision: row.precision,
      fpr: row.fpr,
      f1: row.f1,
      f2: row.f2,
      review_rate: row.review_rate,
      verifier_baseline: report.verifier_baseline
    }
  end

  defp find_threshold_row(rows, target) do
    Enum.find(rows, List.first(rows), fn row ->
      abs(row.threshold - target) < 1.0e-9
    end)
  end

  defp build_operational_metrics(records, combined_report, entry, opts) do
    include_unfaithful? = Keyword.get(opts, :include_ocr_unfaithful, false) == true
    eligible_shadows = collect_eligible_shadows(records, include_unfaithful?)
    latencies = collect_numeric_values(eligible_shadows, & &1["latency_ms"]) |> Enum.sort()
    input_tokens = collect_numeric_values(eligible_shadows, &extract_input_tokens/1)
    output_tokens = collect_numeric_values(eligible_shadows, &extract_output_tokens/1)
    costs = collect_numeric_values(eligible_shadows, &extract_total_cost/1)
    failures = Enum.count(eligible_shadows, &(&1["status"] == "verification_failed"))
    replay_failures = get_in(entry, [:replay_summary, :failed])
    doc_skips = get_in(entry, [:replay_summary, :document_skips]) || %{}

    %{
      evaluated_count: combined_report.evaluated_count,
      failures: max(failures, replay_failures || 0),
      document_skips: doc_skips,
      latency_p50_ms: percentile(latencies, 0.50),
      latency_p95_ms: percentile(latencies, 0.95),
      latency_mean_ms: mean(latencies),
      avg_input_tokens: mean(input_tokens),
      avg_output_tokens: mean(output_tokens),
      total_cost: if(costs == [], do: nil, else: Enum.sum(costs))
    }
  end

  defp collect_eligible_shadows(records, include_unfaithful?) do
    Enum.flat_map(records, &eligible_shadow_list(&1, include_unfaithful?))
  end

  defp eligible_shadow_list(record, include_unfaithful?) do
    if eligible_for_ops?(record, include_unfaithful?) do
      case record_shadow(record) do
        %{} = shadow -> [shadow]
        _other -> []
      end
    else
      []
    end
  end

  defp eligible_for_ops?(record, include_unfaithful?) do
    faithful_val =
      if eval_record?(record) do
        record["ocr_faithful"]
      else
        get_in(record, ["label", "ocr_faithful"])
      end

    include_unfaithful? or faithful_val != false
  end

  defp eval_record?(record) do
    Map.has_key?(record, "expected_verdict") or Map.has_key?(record, "baseline_jev")
  end

  defp record_shadow(record) do
    if eval_record?(record) do
      record["baseline_jev"]
    else
      latest_run_shadow(record)
    end
  end

  defp latest_run_shadow(%{"processing_runs" => runs}) when is_list(runs) do
    runs
    |> Enum.filter(&(is_map(&1) and &1["status"] == "success"))
    |> List.last()
    |> case do
      %{"typesafe_shadow" => %{} = shadow} -> shadow
      _other -> nil
    end
  end

  defp latest_run_shadow(_record), do: nil

  defp collect_numeric_values(shadows, extractor) do
    shadows
    |> Enum.map(extractor)
    |> Enum.filter(&is_number/1)
  end

  defp extract_input_tokens(%{"usage" => %{} = usage}) do
    usage["input_tokens"] || usage["prompt_tokens"]
  end

  defp extract_input_tokens(_shadow), do: nil

  defp extract_output_tokens(%{"usage" => %{} = usage}) do
    usage["output_tokens"] || usage["completion_tokens"]
  end

  defp extract_output_tokens(_shadow), do: nil

  defp extract_total_cost(%{"usage" => %{"total_cost" => cost}}) when is_number(cost), do: cost
  defp extract_total_cost(%{"usage" => %{"cost" => cost}}) when is_number(cost), do: cost

  defp extract_total_cost(%{"usage" => %{"cost" => %{"total" => cost}}}) when is_number(cost),
    do: cost

  defp extract_total_cost(_shadow), do: nil

  defp extract_shadow_values(records, key, fallback) do
    values =
      records
      |> Enum.map(&record_shadow/1)
      |> Enum.filter(&is_map/1)
      |> Enum.map(&Map.get(&1, key))
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.sort()

    resolved_list(values, fallback)
  end

  defp resolved_list([], nil), do: []
  defp resolved_list([], fallback) when is_binary(fallback), do: [fallback]
  defp resolved_list(list, _fallback), do: list

  # --- Report Assembly ---

  defp build_comparison_report(entries, tune_splits, eval_splits, opts) do
    leaderboard_split = choose_leaderboard_split(entries)
    sorted_entries = sort_entries(entries, leaderboard_split)

    %{
      source: Keyword.get(opts, :source, "compare"),
      tune_splits: tune_splits,
      eval_splits: eval_splits,
      leaderboard_split: leaderboard_split,
      verifier_baseline: select_baseline(sorted_entries, :test),
      tune_verifier_baseline: select_baseline(sorted_entries, :tune),
      combined_verifier_baseline: select_baseline(sorted_entries, :combined),
      entries: sorted_entries
    }
  end

  defp choose_leaderboard_split(entries) do
    if Enum.any?(entries, &(&1.test.evaluated_count > 0)), do: :test, else: :combined
  end

  defp sort_entries(entries, slice_key) do
    Enum.sort_by(entries, fn entry ->
      slice = Map.fetch!(entry, slice_key)
      {-(slice.f2 || -1.0), -(slice.recall || -1.0), entry.label}
    end)
  end

  defp select_baseline(entries, slice_key) do
    entries
    |> Enum.map(&Map.fetch!(&1, slice_key))
    |> Enum.filter(&(is_map(&1.verifier_baseline) and &1.evaluated_count > 0))
    |> Enum.max_by(& &1.evaluated_count, fn -> nil end)
    |> case do
      nil -> nil
      slice -> slice.verifier_baseline
    end
  end

  # --- Formatting ---

  defp format_header(report) do
    [
      "# Decision Model Benchmark Comparison",
      "  source: #{report.source}",
      "  calibration policy: best F2 on [#{Enum.join(report.tune_splits, ",")}] -> " <>
        "locked eval on [#{Enum.join(report.eval_splits, ",")}]"
    ]
    |> Enum.join("\n")
  end

  defp format_metrics_section(title, entries, slice_key, baseline) do
    rows =
      Enum.filter(entries, fn entry ->
        Map.fetch!(entry, slice_key).evaluated_count > 0
      end)

    if rows == [] do
      nil
    else
      header =
        "| Model | Thresh | Source | n | Pos | TP | FN | FP | TN | Recall | Prec | FPR | F1 | F2 | Review% |"

      sep =
        "| --- | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |"

      model_lines = Enum.map(rows, &format_entry_metrics_row(&1, slice_key))
      baseline_lines = format_baseline_row(baseline)

      (["## #{title}", "", header, sep] ++ model_lines ++ baseline_lines)
      |> Enum.join("\n")
    end
  end

  defp format_entry_metrics_row(entry, slice_key) do
    slice = Map.fetch!(entry, slice_key)

    cols = [
      entry.label,
      format_prob(entry.locked_threshold),
      Atom.to_string(entry.threshold_source),
      Integer.to_string(slice.evaluated_count),
      Integer.to_string(slice.positive_count),
      Integer.to_string(slice.tp),
      Integer.to_string(slice.fn_count),
      Integer.to_string(slice.fp),
      Integer.to_string(slice.tn),
      format_pct(slice.recall),
      format_pct(slice.precision),
      format_pct(slice.fpr),
      format_pct(slice.f1),
      format_pct(slice.f2),
      format_pct(slice.review_rate)
    ]

    "| " <> Enum.join(cols, " | ") <> " |"
  end

  defp format_baseline_row(nil), do: []

  defp format_baseline_row(baseline) do
    pos = baseline.tp + baseline.fn_count

    cols = [
      "Prod LLM Verifier",
      "-",
      "baseline",
      Integer.to_string(baseline.evaluated_count),
      Integer.to_string(pos),
      Integer.to_string(baseline.tp),
      Integer.to_string(baseline.fn_count),
      Integer.to_string(baseline.fp),
      Integer.to_string(baseline.tn),
      format_pct(baseline.recall),
      format_pct(baseline.precision),
      format_pct(baseline.fpr),
      format_pct(baseline.f1),
      format_pct(baseline.f2),
      format_pct(baseline.review_rate)
    ]

    ["| " <> Enum.join(cols, " | ") <> " |"]
  end

  defp format_operational_section(entries) do
    header =
      "| Model | Provider | Mode | Prompt | Eval | Fail | Doc Skips | " <>
        "p50 ms | p95 ms | Avg In Tok | Avg Out Tok | Total Cost |"

    sep =
      "| --- | --- | --- | --- | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: |"

    rows =
      Enum.map(entries, fn entry ->
        ops = entry.operational

        cols = [
          entry.label,
          join_or_na(entry.providers),
          join_or_na(entry.input_modes),
          join_or_na(entry.prompt_versions),
          Integer.to_string(ops.evaluated_count),
          Integer.to_string(ops.failures),
          format_doc_skips(ops.document_skips),
          format_ms(ops.latency_p50_ms),
          format_ms(ops.latency_p95_ms),
          format_float_or_na(ops.avg_input_tokens),
          format_float_or_na(ops.avg_output_tokens),
          format_cost(ops.total_cost)
        ]

        "| " <> Enum.join(cols, " | ") <> " |"
      end)

    (["## Operational Metrics", "", header, sep] ++ rows)
    |> Enum.join("\n")
  end

  # --- JSON Serialization ---

  defp serialize_entry(entry) do
    %{
      "label" => entry.label,
      "path" => entry.path,
      "locked_threshold" => entry.locked_threshold,
      "threshold_source" => Atom.to_string(entry.threshold_source),
      "models" => entry.models,
      "providers" => entry.providers,
      "input_modes" => entry.input_modes,
      "prompt_versions" => entry.prompt_versions,
      "tune" => serialize_metrics_slice(entry.tune),
      "test" => serialize_metrics_slice(entry.test),
      "combined" => serialize_metrics_slice(entry.combined),
      "operational" => serialize_operational(entry.operational)
    }
  end

  defp serialize_metrics_slice(nil), do: nil

  defp serialize_metrics_slice(slice) do
    %{
      "evaluated_count" => slice.evaluated_count,
      "positive_count" => Map.get(slice, :positive_count, slice.tp + slice.fn_count),
      "negative_count" => Map.get(slice, :negative_count, slice.fp + slice.tn),
      "tp" => slice.tp,
      "fn" => slice.fn_count,
      "fp" => slice.fp,
      "tn" => slice.tn,
      "recall" => slice.recall,
      "precision" => slice.precision,
      "fpr" => slice.fpr,
      "f1" => slice.f1,
      "f2" => slice.f2,
      "review_rate" => slice.review_rate
    }
  end

  defp serialize_operational(ops) do
    %{
      "evaluated_count" => ops.evaluated_count,
      "failures" => ops.failures,
      "document_skips" => Map.new(ops.document_skips, fn {k, v} -> {to_string(k), v} end),
      "latency_p50_ms" => ops.latency_p50_ms,
      "latency_p95_ms" => ops.latency_p95_ms,
      "latency_mean_ms" => ops.latency_mean_ms,
      "avg_input_tokens" => ops.avg_input_tokens,
      "avg_output_tokens" => ops.avg_output_tokens,
      "total_cost" => ops.total_cost
    }
  end

  defp maybe_write_json(nil, _report), do: :ok

  defp maybe_write_json(path, report) when is_binary(path) do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, Jason.encode!(to_json_map(report), pretty: true) <> "\n") do
      :ok
    else
      {:error, reason} -> {:error, {:json_write_failed, path, reason}}
    end
  end

  # --- Helpers ---

  defp normalize_split_opt(nil, default), do: {:ok, default}

  defp normalize_split_opt(splits, _default) when is_list(splits) do
    cleaned = splits |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == ""))
    if cleaned == [], do: {:error, :invalid_splits}, else: {:ok, cleaned}
  end

  defp normalize_split_opt(splits, _default) when is_binary(splits) do
    cleaned = splits |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    if cleaned == [], do: {:error, :invalid_splits}, else: {:ok, cleaned}
  end

  defp normalize_split_opt(other, _default), do: {:error, {:invalid_splits, other}}

  defp map_while_ok(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      error -> error
    end
  end

  defp percentile([], _q), do: nil

  defp percentile(sorted, q) do
    idx =
      sorted
      |> length()
      |> Kernel.-(1)
      |> Kernel.*(q)
      |> round()

    Enum.at(sorted, idx)
  end

  defp mean([]), do: nil
  defp mean(values), do: Enum.sum(values) / length(values)

  defp format_prob(val) when is_number(val), do: :erlang.float_to_binary(val / 1, decimals: 2)
  defp format_pct(nil), do: "n/a"
  defp format_pct(val), do: :erlang.float_to_binary(val * 100.0, decimals: 1) <> "%"
  defp format_ms(nil), do: "n/a"
  defp format_ms(val), do: Integer.to_string(round(val))
  defp format_float_or_na(nil), do: "n/a"
  defp format_float_or_na(val), do: :erlang.float_to_binary(val / 1, decimals: 1)
  defp format_cost(nil), do: "n/a"
  defp format_cost(val), do: "$" <> :erlang.float_to_binary(val / 1, decimals: 4)
  defp join_or_na([]), do: "n/a"
  defp join_or_na(values), do: Enum.join(values, ",")

  defp format_doc_skips(skips) when map_size(skips) == 0, do: "none"

  defp format_doc_skips(skips) do
    skips
    |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
    |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v}" end)
  end
end
