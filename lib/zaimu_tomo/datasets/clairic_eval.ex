defmodule ZaimuTomo.Datasets.ClairicEval do
  @moduledoc """
  Offline evaluation and calibration runner that benchmarks
  `ZaimuTomo.ClairicClient` against either a canonical dataset
  (`canonical.jsonl`) or exported evaluation JSONL slices
  (`eval/representative.jsonl` or `eval/challenge.jsonl`).

  Compares Clairic's extracted fields against `ground_truth` side-by-side with
  each row's recorded `candidate_extraction` (the authoritative baseline) on
  the exact same matched subset of succeeded rows, keeping request/transport
  errors separate from model regressions. Supports concurrent execution,
  split filtering, incremental JSONL output, offline calibration sweeps
  (`--from-report`), and harness impact tracking.
  """

  alias ZaimuTomo.ClairicClient
  alias ZaimuTomo.Datasets.ClairicCalibration
  alias ZaimuTomo.Datasets.Exporters
  alias ZaimuTomo.Datasets.JSONL
  alias ZaimuTomo.DocumentProcessing.ExtractedData
  alias ZaimuTomo.Storage

  @core_fields ~w(amount_to_pay_cents invoice_date invoice_number currency issuer)
  @all_fields @core_fields ++ ["reason_for_payment"]
  @valid_splits ~w(train validation test)
  @version_regex ~r/\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z/

  @type matched_field_stats :: %{
          clairic_correct: non_neg_integer(),
          baseline_correct: non_neg_integer(),
          total: non_neg_integer()
        }

  @type summary :: %{
          source: String.t(),
          model: String.t() | nil,
          endpoint_style: atom(),
          concurrency: pos_integer(),
          dry_run: boolean(),
          total: non_neg_integer(),
          evaluated: non_neg_integer(),
          succeeded: non_neg_integer(),
          errors: non_neg_integer(),
          error_docs: [term()],
          error_counts: %{String.t() => non_neg_integer()},
          skipped: non_neg_integer(),
          truncated: non_neg_integer(),
          clairic_core_exact: non_neg_integer(),
          clairic_all_exact: non_neg_integer(),
          comparable_succeeded: non_neg_integer(),
          matched_clairic_core_exact: non_neg_integer(),
          matched_clairic_all_exact: non_neg_integer(),
          baseline_core_exact: non_neg_integer(),
          baseline_all_exact: non_neg_integer(),
          head_to_head: %{
            clairic_wins: [term()],
            baseline_wins: [term()],
            both_exact: non_neg_integer(),
            both_wrong: non_neg_integer()
          },
          per_field: %{String.t() => matched_field_stats()},
          confidence: %{
            correct_mean: float() | nil,
            incorrect_mean: float() | nil,
            correct_samples: non_neg_integer(),
            incorrect_samples: non_neg_integer()
          },
          harness: %{
            String.t() => %{fired: non_neg_integer(), correct: non_neg_integer()}
          },
          field_diagnostics: %{
            per_field: [map()],
            invoice_number_modes: map()
          },
          confidence_sweep: [map()],
          invoice_number_p_null_sweep: [map()],
          usage: %{
            input_tokens: non_neg_integer(),
            passes: non_neg_integer()
          },
          latency_ms: %{
            mean: non_neg_integer() | nil,
            p50: non_neg_integer() | nil,
            p95: non_neg_integer() | nil
          },
          output_path: String.t() | nil
        }

  @doc """
  Evaluates Clairic on a `canonical.jsonl` or `eval/*.jsonl` file, or
  re-aggregates calibration sweeps offline from a saved `:from_report` JSONL.

  ## Options

    * `:input` — local path to `canonical.jsonl` or `eval/*.jsonl` (when paired
      with `:from_report`, backfills baseline extractions offline without HTTP
      requests).
    * `:from_s3` — when `true`, reads `datasets/<version>/canonical.jsonl` from
      S3 (requires `:version`).
    * `:version` — dataset version tag required when `:from_s3` is `true`.
    * `:s3_key` — S3 key of an exported JSONL object.
    * `:from_report` — local path to a previously saved `--output` JSONL file
      to re-run calibration sweeps offline without HTTP requests.
    * `:splits` — optional split filter (`"train,validation"`, `"test"`, `"all"`,
      or a list of split names; default `:all`).
    * `:output` — optional local path to write per-document JSONL results
      incrementally as each row finishes.
    * `:limit` — optional positive integer capping the number of eligible rows
      evaluated.
    * `:concurrency` — positive integer controlling concurrent requests
      (default `1`).
    * `:dry_run` — when `true`, validates inputs and Clairic configuration
      without making HTTP requests (default `false`).
    * `:clairic_opts` — keyword options forwarded to `ZaimuTomo.ClairicClient`.
  """
  @spec run(keyword()) :: {:ok, summary()} | {:error, term()}
  def run(opts) when is_list(opts) do
    case Keyword.get(opts, :from_report) do
      path when is_binary(path) and path != "" ->
        run_from_report(path, opts)

      _none ->
        run_live_eval(opts)
    end
  end

  defp run_from_report(path, opts) do
    with {:ok, raw} <- read_local_source_raw(path),
         {:ok, rows} <- JSONL.decode(raw),
         {:ok, splits} <- normalize_splits(Keyword.get(opts, :splits)),
         {:ok, enriched} <- maybe_backfill_baselines(rows, Keyword.get(opts, :input)) do
      {filtered, skipped} = filter_report_splits(enriched, splits)

      cfg = %{
        endpoint_style: :offline_report,
        model: nil,
        harness: ClairicClient.Harness.defaults()
      }

      {:ok,
       aggregate_summary(
         path,
         cfg,
         1,
         length(rows),
         skipped,
         filtered,
         nil
       )}
    end
  end

  defp run_live_eval(opts) do
    clairic_opts = Keyword.get(opts, :clairic_opts, [])
    dry_run? = Keyword.get(opts, :dry_run, false)
    output_path = Keyword.get(opts, :output)

    with {:ok, source_label, raw} <- load_source(opts),
         {:ok, rows} <- JSONL.decode(raw),
         {:ok, splits} <- normalize_splits(Keyword.get(opts, :splits)),
         {:ok, limit} <- validate_positive_opt(Keyword.get(opts, :limit), :invalid_limit, true),
         {:ok, concurrency} <-
           validate_positive_opt(Keyword.get(opts, :concurrency, 1), :invalid_concurrency, false),
         {:ok, cfg} <- ClairicClient.validate_config(clairic_opts) do
      {eligible, skipped} = partition_eligible(rows, splits, limit)

      execute_eval(dry_run?, %{
        source_label: source_label,
        cfg: cfg,
        concurrency: concurrency,
        total: length(rows),
        eligible: eligible,
        skipped: skipped,
        clairic_opts: clairic_opts,
        output_path: output_path
      })
    end
  end

  @doc "Formats an evaluation summary for CLI / release output."
  @spec format_summary(summary()) :: String.t()
  def format_summary(%{dry_run: true} = summary) do
    "Clairic eval [#{summary.endpoint_style} / #{summary.model || "default"}] (dry run): " <>
      "source=#{summary.source}, eligible=#{summary.evaluated}, skipped=#{summary.skipped}, " <>
      "total=#{summary.total}, concurrency=#{summary.concurrency}"
  end

  def format_summary(summary) do
    lines =
      [
        "Clairic eval [#{summary.endpoint_style} / #{summary.model || "default"}]",
        "  source:    #{summary.source}",
        "  rows:      evaluated=#{summary.evaluated}, succeeded=#{summary.succeeded}, " <>
          "errors=#{summary.errors}, skipped=#{summary.skipped}, truncated=#{summary.truncated}",
        "  clairic (all succeeded): core=#{format_rate(summary.clairic_core_exact, summary.succeeded)}, " <>
          "all=#{format_rate(summary.clairic_all_exact, summary.succeeded)}",
        "  matched vs baseline (n=#{summary.comparable_succeeded}, succeeded rows with baseline):",
        "    exact (5 core fields): clairic=#{format_rate(summary.matched_clairic_core_exact, summary.comparable_succeeded)} " <>
          "vs baseline=#{format_rate(summary.baseline_core_exact, summary.comparable_succeeded)}",
        "    exact (all 6 fields):  clairic=#{format_rate(summary.matched_clairic_all_exact, summary.comparable_succeeded)} " <>
          "vs baseline=#{format_rate(summary.baseline_all_exact, summary.comparable_succeeded)}",
        "    head-to-head (core):   clairic_wins=#{length(summary.head_to_head.clairic_wins)}, " <>
          "baseline_wins=#{length(summary.head_to_head.baseline_wins)}, " <>
          "both_exact=#{summary.head_to_head.both_exact}, both_wrong=#{summary.head_to_head.both_wrong}",
        "    per-field accuracy:"
      ] ++
        Enum.map(@all_fields, fn field ->
          stats = Map.fetch!(summary.per_field, field)

          "      #{String.pad_trailing(field, 20)} clairic=#{format_rate(stats.clairic_correct, stats.total)} " <>
            "vs baseline=#{format_rate(stats.baseline_correct, stats.total)}"
        end) ++
        [
          "  confidence: correct_mean=#{format_float(summary.confidence.correct_mean)} " <>
            "(n=#{summary.confidence.correct_samples}), " <>
            "incorrect_mean=#{format_float(summary.confidence.incorrect_mean)} " <>
            "(n=#{summary.confidence.incorrect_samples})",
          "  usage:      input_tokens=#{summary.usage.input_tokens}, passes=#{summary.usage.passes}",
          "  latency_ms: mean=#{format_int(summary.latency_ms.mean)}, " <>
            "p50=#{format_int(summary.latency_ms.p50)}, p95=#{format_int(summary.latency_ms.p95)}"
        ] ++
        ClairicCalibration.format_sections(summary) ++
        optional_win_loss_lines(summary.head_to_head) ++
        optional_error_lines(summary.error_counts, summary.error_docs) ++
        optional_output_line(summary.output_path)

    Enum.join(lines, "\n")
  end

  defp execute_eval(true, ctx) do
    {:ok,
     build_dry_run_summary(
       ctx.source_label,
       ctx.cfg,
       ctx.concurrency,
       ctx.total,
       length(ctx.eligible),
       ctx.skipped
     )}
  end

  defp execute_eval(false, ctx) do
    with {:ok, results} <- run_and_stream(ctx) do
      {:ok,
       aggregate_summary(
         ctx.source_label,
         ctx.cfg,
         ctx.concurrency,
         ctx.total,
         ctx.skipped,
         results,
         ctx.output_path
       )}
    end
  end

  defp run_and_stream(ctx) do
    with {:ok, writer} <- open_output(ctx.output_path) do
      try do
        results =
          ctx.eligible
          |> stream_evaluate(ctx.clairic_opts, ctx.concurrency)
          |> Enum.map(fn result ->
            write_jsonl_row(writer, result)
            result
          end)

        {:ok, results}
      after
        close_output(writer)
      end
    end
  end

  defp stream_evaluate(rows, clairic_opts, 1) do
    Stream.map(rows, &evaluate_row(&1, clairic_opts))
  end

  defp stream_evaluate(rows, clairic_opts, concurrency) do
    Task.async_stream(
      rows,
      &evaluate_row(&1, clairic_opts),
      max_concurrency: concurrency,
      timeout: :infinity,
      ordered: true
    )
    |> Stream.map(fn {:ok, result} -> result end)
  end

  defp open_output(nil), do: {:ok, nil}

  defp open_output(path) when is_binary(path) and path != "" do
    with :ok <- File.mkdir_p(Path.dirname(path)),
         {:ok, device} <- File.open(path, [:write, :utf8]) do
      {:ok, device}
    else
      {:error, reason} -> {:error, {:output_write_failed, path, reason}}
    end
  end

  defp write_jsonl_row(nil, _row), do: :ok
  defp write_jsonl_row(device, row), do: IO.write(device, Jason.encode!(row) <> "\n")

  defp close_output(nil), do: :ok
  defp close_output(device), do: File.close(device)

  defp optional_win_loss_lines(%{clairic_wins: wins, baseline_wins: losses}) do
    []
    |> maybe_append(wins != [], "  clairic_win_docs:  #{Enum.join(wins, ", ")}")
    |> maybe_append(losses != [], "  baseline_win_docs: #{Enum.join(losses, ", ")}")
  end

  defp optional_error_lines(error_counts, _error_docs) when map_size(error_counts) == 0, do: []

  defp optional_error_lines(error_counts, error_docs) do
    formatted =
      error_counts
      |> Enum.sort()
      |> Enum.map_join(", ", fn {code, count} -> "#{code}=#{count}" end)

    [
      "  error_classes:     #{formatted}",
      "  error_docs:        #{Enum.join(error_docs, ", ")}"
    ]
  end

  defp optional_output_line(nil), do: []
  defp optional_output_line(path), do: ["  report_jsonl:      #{path}"]

  defp maybe_append(list, true, item), do: list ++ [item]
  defp maybe_append(list, false, _item), do: list

  defp evaluate_row(row, clairic_opts) do
    strict_free_text? = row["human_thumbs"] == false

    baseline_diffs =
      baseline_diffs_for(row["candidate_extraction"], row["ground_truth"], strict_free_text?)

    base = base_result_row(row, baseline_diffs)

    case ClairicClient.extract_invoice(
           row["ocr_markdown"],
           row["currency_hint"] || "",
           clairic_opts
         ) do
      {:ok, result} -> build_success_row(base, result, row["ground_truth"], strict_free_text?)
      {:error, reason} -> build_error_row(base, reason)
    end
  end

  defp baseline_diffs_for(baseline, ground_truth, strict_free_text?) when is_map(baseline),
    do: Exporters.diff_invoice_fields(baseline, ground_truth, strict_free_text?)

  defp baseline_diffs_for(_baseline, _ground_truth, _strict_free_text?), do: nil

  defp base_result_row(row, baseline_diffs) do
    %{
      "document_id" => row["document_id"],
      "extracted_content_id" => row["extracted_content_id"],
      "split" => row["split"],
      "challenge_eval" => row["challenge_eval"] == true,
      "ocr_faithful" => row["ocr_faithful"],
      "error_tags" => row["error_tags"] || [],
      "ground_truth" => row["ground_truth"],
      "baseline" => row["candidate_extraction"],
      "baseline_diffs" => baseline_diffs,
      "baseline_core_exact" => is_list(baseline_diffs) and core_exact?(baseline_diffs),
      "baseline_all_exact" => baseline_diffs == []
    }
  end

  defp build_success_row(base, result, ground_truth, strict_free_text?) do
    clairic_map = extracted_data_to_map(result.extracted_data)
    clairic_diffs = Exporters.diff_invoice_fields(clairic_map, ground_truth, strict_free_text?)
    interventions = Map.get(result, :harness_interventions, [])
    guesses = Map.get(result, :guesses, %{})

    invoice_number_eval =
      ClairicCalibration.build_invoice_number_eval(
        clairic_map,
        ground_truth,
        result.fields,
        guesses,
        interventions
      )

    Map.merge(base, %{
      "status" => "ok",
      "model" => result.model,
      "schema_version" => result.schema_version,
      "clairic" => clairic_map,
      "clairic_diffs" => clairic_diffs,
      "clairic_core_exact" => core_exact?(clairic_diffs),
      "clairic_all_exact" => clairic_diffs == [],
      "fields" => result.fields,
      "harness_interventions" => interventions,
      "invoice_number_eval" => invoice_number_eval,
      "truncated" => result.truncated,
      "usage" => result.usage,
      "latency_ms" => result.latency_ms
    })
  end

  defp build_error_row(base, reason) do
    Map.merge(base, %{
      "status" => "error",
      "error" => format_error_class(reason),
      "clairic" => nil,
      "clairic_diffs" => nil,
      "clairic_core_exact" => false,
      "clairic_all_exact" => false,
      "fields" => %{},
      "harness_interventions" => [],
      "invoice_number_eval" => nil,
      "truncated" => false,
      "usage" => %{},
      "latency_ms" => nil
    })
  end

  defp aggregate_summary(source, cfg, concurrency, total, skipped, results, output_path) do
    succeeded = Enum.filter(results, &(&1["status"] == "ok"))
    errored = Enum.filter(results, &(&1["status"] == "error"))
    comparable = Enum.filter(succeeded, &is_list(&1["baseline_diffs"]))

    min_conf =
      get_in(cfg, [:harness, :invoice_number_min_confidence]) ||
        ClairicClient.Harness.defaults().invoice_number_min_confidence

    %{
      source: source,
      model: resolved_model(succeeded, cfg),
      endpoint_style: cfg.endpoint_style,
      concurrency: concurrency,
      dry_run: false,
      total: total,
      evaluated: length(results),
      succeeded: length(succeeded),
      errors: length(errored),
      error_docs: Enum.map(errored, & &1["document_id"]),
      error_counts: Enum.frequencies_by(errored, & &1["error"]),
      skipped: skipped,
      truncated: Enum.count(succeeded, &(&1["truncated"] == true)),
      clairic_core_exact: Enum.count(succeeded, &(&1["clairic_core_exact"] == true)),
      clairic_all_exact: Enum.count(succeeded, &(&1["clairic_all_exact"] == true)),
      comparable_succeeded: length(comparable),
      matched_clairic_core_exact: Enum.count(comparable, &(&1["clairic_core_exact"] == true)),
      matched_clairic_all_exact: Enum.count(comparable, &(&1["clairic_all_exact"] == true)),
      baseline_core_exact: Enum.count(comparable, &(&1["baseline_core_exact"] == true)),
      baseline_all_exact: Enum.count(comparable, &(&1["baseline_all_exact"] == true)),
      head_to_head: compute_head_to_head(comparable),
      per_field: compute_per_field(comparable),
      confidence: compute_confidence(succeeded),
      harness: ClairicCalibration.compute_harness_stats(succeeded),
      field_diagnostics: ClairicCalibration.compute_field_diagnostics(succeeded),
      confidence_sweep: ClairicCalibration.compute_confidence_sweep(succeeded),
      invoice_number_p_null_sweep:
        ClairicCalibration.compute_invoice_number_p_null_sweep(
          succeeded,
          ClairicCalibration.p_null_thresholds(),
          min_conf
        ),
      usage: compute_usage(succeeded),
      latency_ms: compute_latency(succeeded),
      output_path: output_path
    }
  end

  defp build_dry_run_summary(source, cfg, concurrency, total, eligible_count, skipped) do
    %{
      source: source,
      model: cfg.model,
      endpoint_style: cfg.endpoint_style,
      concurrency: concurrency,
      dry_run: true,
      total: total,
      evaluated: eligible_count,
      succeeded: 0,
      errors: 0,
      error_docs: [],
      error_counts: %{},
      skipped: skipped,
      truncated: 0,
      clairic_core_exact: 0,
      clairic_all_exact: 0,
      comparable_succeeded: 0,
      matched_clairic_core_exact: 0,
      matched_clairic_all_exact: 0,
      baseline_core_exact: 0,
      baseline_all_exact: 0,
      head_to_head: %{clairic_wins: [], baseline_wins: [], both_exact: 0, both_wrong: 0},
      per_field:
        Map.new(@all_fields, fn field ->
          {field, %{clairic_correct: 0, baseline_correct: 0, total: 0}}
        end),
      confidence: %{
        correct_mean: nil,
        incorrect_mean: nil,
        correct_samples: 0,
        incorrect_samples: 0
      },
      harness: %{},
      field_diagnostics: %{per_field: [], invoice_number_modes: %{}},
      confidence_sweep: [],
      invoice_number_p_null_sweep: [],
      usage: %{input_tokens: 0, passes: 0},
      latency_ms: %{mean: nil, p50: nil, p95: nil},
      output_path: nil
    }
  end

  defp compute_head_to_head(comparable_rows) do
    initial = %{clairic_wins: [], baseline_wins: [], both_exact: 0, both_wrong: 0}

    comparable_rows
    |> Enum.reduce(initial, fn row, acc ->
      case {row["clairic_core_exact"], row["baseline_core_exact"]} do
        {true, true} -> %{acc | both_exact: acc.both_exact + 1}
        {true, false} -> %{acc | clairic_wins: [row["document_id"] | acc.clairic_wins]}
        {false, true} -> %{acc | baseline_wins: [row["document_id"] | acc.baseline_wins]}
        {false, false} -> %{acc | both_wrong: acc.both_wrong + 1}
      end
    end)
    |> Map.update!(:clairic_wins, &Enum.reverse/1)
    |> Map.update!(:baseline_wins, &Enum.reverse/1)
  end

  defp compute_per_field(comparable_rows) do
    total = length(comparable_rows)

    Map.new(@all_fields, fn field ->
      clairic_correct = Enum.count(comparable_rows, &(field not in &1["clairic_diffs"]))
      baseline_correct = Enum.count(comparable_rows, &(field not in &1["baseline_diffs"]))

      {field,
       %{
         clairic_correct: clairic_correct,
         baseline_correct: baseline_correct,
         total: total
       }}
    end)
  end

  defp compute_confidence(succeeded) do
    {correct, incorrect} = Enum.reduce(succeeded, {[], []}, &accumulate_row_confidence/2)

    %{
      correct_mean: mean_float(correct),
      incorrect_mean: mean_float(incorrect),
      correct_samples: length(correct),
      incorrect_samples: length(incorrect)
    }
  end

  defp accumulate_row_confidence(row, acc) do
    diffs = MapSet.new(row["clairic_diffs"])
    fields = row["fields"] || %{}

    Enum.reduce(@all_fields, acc, fn field, field_acc ->
      accumulate_field_confidence(
        get_in(fields, [field, "confidence"]),
        MapSet.member?(diffs, field),
        field_acc
      )
    end)
  end

  defp accumulate_field_confidence(score, true, {c_acc, i_acc}) when is_number(score),
    do: {c_acc, [score / 1 | i_acc]}

  defp accumulate_field_confidence(score, false, {c_acc, i_acc}) when is_number(score),
    do: {[score / 1 | c_acc], i_acc}

  defp accumulate_field_confidence(_score, _diff?, acc), do: acc

  defp compute_usage(succeeded) do
    Enum.reduce(succeeded, %{input_tokens: 0, passes: 0}, fn row, acc ->
      usage = row["usage"] || %{}

      %{
        input_tokens: acc.input_tokens + non_neg_int(usage["input_tokens"]),
        passes: acc.passes + non_neg_int(usage["passes"])
      }
    end)
  end

  defp compute_latency(succeeded) do
    latencies =
      succeeded
      |> Enum.map(& &1["latency_ms"])
      |> Enum.filter(&is_integer/1)
      |> Enum.sort()

    case latencies do
      [] ->
        %{mean: nil, p50: nil, p95: nil}

      values ->
        %{
          mean: round(Enum.sum(values) / length(values)),
          p50: percentile(values, 0.50),
          p95: percentile(values, 0.95)
        }
    end
  end

  defp percentile(sorted, ratio) do
    index = max(ceil(length(sorted) * ratio) - 1, 0)
    Enum.at(sorted, min(index, length(sorted) - 1))
  end

  defp mean_float([]), do: nil
  defp mean_float(values), do: Float.round(Enum.sum(values) / length(values), 4)

  defp non_neg_int(val) when is_integer(val) and val >= 0, do: val
  defp non_neg_int(_val), do: 0

  defp resolved_model([%{"model" => model} | _], _cfg) when is_binary(model) and model != "",
    do: model

  defp resolved_model(_succeeded, cfg), do: cfg.model

  defp core_exact?(diffs), do: Enum.all?(@core_fields, &(&1 not in diffs))

  defp extracted_data_to_map(%ExtractedData{} = data) do
    Map.new(@all_fields, fn field ->
      {field, Map.get(data, String.to_existing_atom(field))}
    end)
  end

  defp format_error_class({:http, status}), do: "http_#{status}"

  defp format_error_class({:cloudflare_error, codes}),
    do: "cloudflare_error:#{Enum.join(codes, ",")}"

  defp format_error_class({:validation_failed, errors}),
    do: "validation_failed:#{errors |> Map.keys() |> Enum.sort() |> Enum.join(",")}"

  defp format_error_class(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp format_error_class(_other), do: "unknown"

  defp partition_eligible(rows, splits, limit) do
    normalized = Enum.map(rows, &normalize_input_row/1)

    {eligible, ineligible} =
      Enum.split_with(normalized, fn row ->
        eligible_row?(row) and split_allowed?(row["split"], splits)
      end)

    bounded =
      case limit do
        nil -> eligible
        cap -> Enum.take(eligible, cap)
      end

    {bounded, length(ineligible)}
  end

  defp normalize_input_row(%{"inputs" => inputs} = record) when is_map(inputs) do
    review_status = get_in(record, ["label", "review_status"])
    gt = get_in(record, ["ground_truth", "extracted_faithful"])
    latest_run = latest_success_run(record)

    candidate =
      latest_run &&
        (get_in(latest_run, ["extraction", "output"]) || latest_run["extracted_data"])

    %{
      "document_id" => record["document_id"] || get_in(record, ["document", "id"]),
      "extracted_content_id" => latest_run && latest_run["extracted_content_id"],
      "split" => get_in(record, ["grouping", "split"]),
      "challenge_eval" => get_in(record, ["grouping", "challenge_eval"]) == true,
      "currency_hint" => get_in(inputs, ["currency_hint"]) || "",
      "ocr_markdown" => get_in(inputs, ["ocr", "markdown"]),
      "ground_truth" => if(review_status in ["approved", "amended"], do: gt, else: nil),
      "candidate_extraction" => candidate,
      "human_thumbs" => get_in(record, ["label", "human_thumbs"]),
      "ocr_faithful" => get_in(record, ["label", "ocr_faithful"]),
      "error_tags" => get_in(record, ["label", "error_tags"]) || []
    }
  end

  defp normalize_input_row(row), do: row

  defp maybe_backfill_baselines(report_rows, nil), do: {:ok, report_rows}
  defp maybe_backfill_baselines(report_rows, ""), do: {:ok, report_rows}

  defp maybe_backfill_baselines(report_rows, input_path) when is_binary(input_path) do
    with {:ok, raw} <- read_local_source_raw(input_path),
         {:ok, source_rows} <- JSONL.decode(raw) do
      normalized = Enum.map(source_rows, &normalize_input_row/1)

      by_content_id =
        Map.new(normalized, fn row -> {row["extracted_content_id"], row} end)
        |> Map.delete(nil)

      by_doc_id =
        Map.new(normalized, fn row -> {row["document_id"], row} end)
        |> Map.delete(nil)

      {:ok, Enum.map(report_rows, &backfill_report_row(&1, by_content_id, by_doc_id))}
    end
  end

  defp backfill_report_row(row, by_content_id, by_doc_id) do
    source =
      Map.get(by_content_id, row["extracted_content_id"]) ||
        Map.get(by_doc_id, row["document_id"])

    if is_map(source) do
      strict_free_text? = source["human_thumbs"] == false
      gt = row["ground_truth"] || source["ground_truth"]
      baseline = row["baseline"] || source["candidate_extraction"]
      baseline_diffs = baseline_diffs_for(baseline, gt, strict_free_text?)

      row
      |> Map.put("document_id", row["document_id"] || source["document_id"])
      |> Map.put("baseline", baseline)
      |> Map.put("baseline_diffs", baseline_diffs)
      |> Map.put("baseline_core_exact", is_list(baseline_diffs) and core_exact?(baseline_diffs))
      |> Map.put("baseline_all_exact", baseline_diffs == [])
    else
      row
    end
  end

  defp latest_success_run(record) do
    (record["processing_runs"] || [])
    |> Enum.filter(&(&1["status"] == "success"))
    |> List.last()
  end

  defp eligible_row?(row) when is_map(row) do
    is_map(row["ground_truth"]) and is_binary(row["ocr_markdown"]) and
      String.trim(row["ocr_markdown"]) != ""
  end

  defp eligible_row?(_row), do: false

  defp filter_report_splits(rows, :all), do: {rows, 0}

  defp filter_report_splits(rows, splits) do
    {matched, dropped} = Enum.split_with(rows, &split_allowed?(&1["split"], splits))
    {matched, length(dropped)}
  end

  defp split_allowed?(_split, :all), do: true
  defp split_allowed?(split, allowed) when is_list(allowed), do: split in allowed

  defp normalize_splits(nil), do: {:ok, :all}
  defp normalize_splits(:all), do: {:ok, :all}
  defp normalize_splits(""), do: {:ok, :all}

  defp normalize_splits(value) when is_binary(value) do
    parts =
      value
      |> String.split(",", trim: true)
      |> Enum.map(&(String.trim(&1) |> String.downcase()))

    case parts do
      [] -> {:ok, :all}
      ["all"] -> {:ok, :all}
      list -> validate_split_list(list)
    end
  end

  defp normalize_splits(list) when is_list(list) do
    list
    |> Enum.map(fn
      item when is_binary(item) -> String.downcase(String.trim(item))
      item when is_atom(item) -> item |> Atom.to_string() |> String.downcase()
      _other -> nil
    end)
    |> validate_split_list()
  end

  defp normalize_splits(_other), do: {:error, :invalid_splits}

  defp validate_split_list(list) do
    if Enum.all?(list, &(&1 in @valid_splits)) do
      {:ok, Enum.uniq(list)}
    else
      {:error, :invalid_splits}
    end
  end

  defp validate_positive_opt(nil, _error, true), do: {:ok, nil}

  defp validate_positive_opt(val, _error, _allow_nil?) when is_integer(val) and val >= 1,
    do: {:ok, val}

  defp validate_positive_opt(_val, error, _allow_nil?), do: {:error, error}

  defp load_source(opts) do
    from_s3? = Keyword.get(opts, :from_s3, false)
    version = Keyword.get(opts, :version)
    input = Keyword.get(opts, :input)
    s3_key = Keyword.get(opts, :s3_key)

    cond do
      from_s3? ->
        load_versioned_s3_canonical(version)

      is_binary(input) and input != "" and is_nil(s3_key) ->
        read_local_source(input)

      is_binary(s3_key) and s3_key != "" and is_nil(input) ->
        read_s3_source(s3_key)

      true ->
        {:error, :missing_source}
    end
  end

  defp load_versioned_s3_canonical(version) when is_binary(version) do
    trimmed = String.trim(version)

    if trimmed =~ @version_regex do
      read_s3_source("datasets/#{trimmed}/canonical.jsonl")
    else
      {:error, :invalid_version}
    end
  end

  defp load_versioned_s3_canonical(_version), do: {:error, :missing_version}

  defp read_local_source(path) do
    with {:ok, raw} <- read_local_source_raw(path) do
      {:ok, path, raw}
    end
  end

  defp read_local_source_raw(path) do
    case File.read(path) do
      {:ok, raw} -> {:ok, raw}
      {:error, reason} -> {:error, {:input_read_failed, path, reason}}
    end
  end

  defp read_s3_source(key) do
    case Storage.read_object(key) do
      {:ok, raw} -> {:ok, "s3://#{key}", raw}
      {:error, reason} -> {:error, {:s3_read_failed, key, reason}}
    end
  end

  defp format_rate(_correct, 0), do: "n/a"

  defp format_rate(correct, total) do
    pct = Float.round(correct / total * 100.0, 1)
    "#{correct}/#{total} (#{pct}%)"
  end

  defp format_float(nil), do: "n/a"
  defp format_float(val), do: :erlang.float_to_binary(val, decimals: 4)

  defp format_int(nil), do: "n/a"
  defp format_int(val), do: Integer.to_string(val)
end
