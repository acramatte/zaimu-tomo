defmodule ZaimuTomo.Datasets.ExtractorEvalTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO, only: [capture_io: 1]
  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias Mix.Tasks.ZaimuTomo.Dataset.EvalExtractor
  alias ZaimuTomo.Datasets.ExtractorEval, as: Eval
  alias ZaimuTomo.Datasets.ExtractorEval.Scoring
  alias ZaimuTomo.DocumentProcessing.ExtractedData

  @swisscom "Swisscom (Suisse) SA"
  @anthropic "Anthropic, PBC"
  @hetzner "Hetzner Online GmbH"
  @flm %{"extractor_backend" => "flm", "extractor_model" => "m1"}
  @ocr "Invoice OCR markdown for doc-"
  @vat_names ["VAT Group AG", "Vattenfall AB", "Vatican Library Shop"]

  describe "issuer hygiene" do
    test "flags addresses, contact details, bank and tax identifiers, and newlines" do
      leaks = [
        postal_address: "Swisscom (Suisse) SA, Alte Tiefenaustrasse 6, 3048 Worblaufen",
        postal_address: "Example AG, CH-8001 Zürich",
        postal_address: "Acme SA, Rue du Lac 12",
        postal_address: "Vendor AG, Postfach 410",
        multiline: "Anthropic, PBC\n548 Market St",
        email: "Acme SA billing@acme.ch",
        iban: "Acme SA CH93 0076 2011 6238 5295 7",
        phone: "Acme AG +41 44 123 45 67",
        vat_uid: "Acme AG CHE-123.456.789",
        vat_uid: "Example AG CHE-123.456.789",
        vat_uid: "Example AG VAT: 123456",
        vat_uid: "Example SA VAT: FR12 345 678 901",
        vat_uid: "Example SA VAT: FR 12 345 678 901",
        vat_uid: "Example SA TVA 123 456",
        vat_uid: "Example AG MWST Nr. 123.456"
      ]

      for {kind, issuer} <- leaks do
        assert kind in Scoring.issuer_hygiene_violations(issuer), "#{kind}: #{inspect(issuer)}"
      end
    end

    test "accepts clean Swiss, EU and US names, including ordinary VAT words" do
      names = [
        @swisscom,
        @anthropic,
        @hetzner,
        "Nous Research Inc.",
        "JUMBO",
        "Hugging Face Inc",
        "Mistral AI SAS",
        "NVIDIA Corporation",
        "Zurich Travel Network (ZVV)",
        "Élhée",
        "CSS Kranken-Versicherung AG",
        "Link, LLC",
        "IKEA AG",
        "Mobility Société Coopérative",
        "Elektrizitätswerk der Stadt Zürich",
        "VAT Group 2026"
      ]

      for issuer <- names ++ @vat_names do
        assert Scoring.issuer_hygiene_violations(issuer) == [], inspect(issuer)
      end
    end

    test "ordinary VAT words can score Core 5/5" do
      for name <- @vat_names do
        assert {:ok, report} =
                 Eval.evaluate_records([replay_row(1, "train", invoice_without_reason(name))])

        assert report.overall.core_5_exact_rate == 1.0
        assert report.overall.issuer_hygiene_by_kind == %{}
      end
    end

    test "an exact match to polluted truth scores 5/5 but flags the truth without exposing it" do
      truth = invoice_without_reason("Exemplum SA, Rue du Lac 12, 1003 Lausanne")
      assert {:ok, report} = Eval.evaluate_records([replay_row(2, "train", truth)])
      assert report.overall.core_5_exact_rate == 1.0
      assert report.overall.issuer_hygiene_violation_count == 0
      assert report.overall.truth_hygiene_violation_count == 1
      assert report.overall.truth_hygiene_by_kind == %{"postal_address" => 1}
      assert Eval.to_json_map(report)["overall"]["truth_hygiene_violation_count"] == 1
      text = Eval.format_report(report)
      assert text =~ "Ground-truth issuer hygiene notes: 1 (postal_address=1)"
      refute text =~ "Exemplum"
      refute text =~ "Rue du Lac"
    end

    test "a different leaked email still counts when the truth contains an email" do
      row = replay_row(1, "train", invoice("Bistro billing@bistro.ch"))
      assert {:ok, same} = Eval.evaluate_records([row])
      assert same.overall.core_5_exact_count == 1
      assert same.overall.issuer_hygiene_violation_count == 0

      changed = %{row | "document_id" => 2, "prediction" => invoice("Bistro wrong@other.ch")}
      assert {:ok, diff} = Eval.evaluate_records([changed])
      assert diff.overall.core_5_exact_count == 0
      assert diff.overall.issuer_hygiene_violation_count == 1
      assert diff.overall.issuer_hygiene_by_kind == %{"email" => 1}
    end
  end

  test "loose issuer matching strips trailing legal suffixes, including compound forms" do
    for {full, short} <- [
          {@anthropic, "Anthropic"},
          {"Nous Research Inc.", "Nous Research"},
          {@hetzner, "Hetzner Online"}
        ] do
      assert Scoring.normalize_issuer_loose(full) == Scoring.normalize_issuer_loose(short)
    end

    dotted = ["S.A.", "S. A.", "S.à r.l.", "S. à r. l.", "B.V.", "L.L.C."]

    for suffix <- dotted ++ ["KG", "GmbH & Co. KG"] do
      assert Scoring.normalize_issuer_loose("Acme " <> suffix) == "acme"
    end

    assert Scoring.normalize_issuer_loose("Booking.com B.V.") == "booking.com"
    refute Scoring.normalize_issuer_loose(@swisscom) == Scoring.normalize_issuer_loose("Sunrise")
  end

  test "reason_for_payment token F1 includes null agreement" do
    assert Scoring.reason_token_f1(nil, nil) == 1.0
    assert Scoring.reason_token_f1("", nil) == 1.0
    assert Scoring.reason_token_f1("Cloud hosting", nil) == 0.0
    assert Scoring.reason_token_f1("Monthly cloud hosting", "Cloud hosting fees") > 0.5
  end

  describe "offline evaluation" do
    test "scores historical extractions against faithful truth only and omits PII" do
      booked = invoice("Booked Only AG")

      booked_only = %{
        "document_id" => 4,
        "grouping" => %{"split" => "train", "challenge_eval" => false},
        "label" => %{"quality" => "amended_unclassified", "ocr_faithful" => true},
        "ground_truth" => %{"extracted_faithful" => nil, "booked_values" => booked},
        "processing_runs" => [%{"status" => "success", "extraction" => %{"output" => booked}}]
      }

      records = [
        canonical(1, "train", @swisscom, 5900),
        canonical(2, "validation", @anthropic, 2000,
          challenge: true,
          prediction: %{"issuer" => "Anthropic, PBC, 548 Market St, 94104 San Francisco"}
        ),
        canonical(3, "test", "Mistral AI SAS", 1499,
          currency: "USD",
          prediction: %{"issuer" => "Mistral AI", "currency" => "CHF"}
        ),
        booked_only,
        canonical(5, "train", "Unfaithful OCR SA", 1000, ocr_faithful: false)
      ]

      assert {:ok, report} = Eval.evaluate_records(records)
      assert %{mode: :offline, total_records: 5, challenge: %{count: 1}} = report
      assert report.skipped == %{missing_ground_truth: 1, ocr_unfaithful: 1}
      assert Enum.sort(Map.keys(report.by_split)) == ~w(test train validation)

      assert %{
               count: 3,
               core_4_exact_count: 2,
               core_5_exact_count: 1,
               core_5_clean_count: 1,
               issuer_hygiene_violation_count: 1,
               per_field: fields
             } = report.overall

      assert fields["currency"].matches == 2
      assert %{exact_matches: 1, loose_matches: 2} = fields["issuer"]

      secrets = ["Swisscom", "Anthropic", "548 Market", "Mistral AI", "INV-1"]
      text = assert_private_report(report, secrets)
      assert text =~ "## Summary"
      assert text =~ "## Per-Field Accuracy"
      assert text =~ "postal_address=1"
    end

    test "filters splits, challenge and OCR faithfulness" do
      rows = [
        canonical(1, "train", "A SA", 100),
        canonical(2, "validation", "B SA", 200, challenge: true),
        canonical(3, "test", "C SA", 300, challenge: true, ocr_faithful: false)
      ]

      assert {:ok, split} = Eval.evaluate_records(rows, splits: "train,validation")
      assert %{overall: %{count: 2}, skipped: %{split_filtered: 1}} = split
      assert {:ok, challenge} = Eval.evaluate_records(rows, challenge_only: true)
      assert %{overall: %{count: 1}, skipped: %{non_challenge: 1, ocr_unfaithful: 1}} = challenge

      opts = [splits: "test", include_ocr_unfaithful: true]
      assert {:ok, %{overall: %{count: 1}}} = Eval.evaluate_records(rows, opts)
    end
  end

  @tag :tmp_dir
  test "compares saved replays and history, counting failures in the denominator", %{tmp_dir: dir} do
    input = Path.join(dir, "canonical.jsonl")
    prompt = Path.join(dir, "candidate_prompt.txt")
    baseline = Path.join(dir, "baseline.jsonl")
    candidate = Path.join(dir, "candidate.jsonl")
    output = Path.join(dir, "compare.json")
    File.write!(prompt, "Extract strictly:\nCurrency: {{currency_hint}}\n{{ocr_markdown}}\n")
    polluted = @swisscom <> ", 3048 Worblaufen"

    write_jsonl(input, [
      canonical(10, "train", @swisscom, 5900, prediction: %{"issuer" => polluted}),
      canonical(11, "validation", @anthropic, 2000,
        challenge: true,
        prediction: %{"issuer" => @anthropic <> ", 94104 San Francisco"}
      ),
      canonical(12, "test", @hetzner, 1428, currency: "EUR")
    ])

    baseline_fun = fn @ocr <> id, _, _ ->
      case id do
        "10" -> success(extraction(10, polluted, 5900), 100, 20, 0.001)
        "11" -> {:error, :missing_structured_output}
        "12" -> success(extraction(12, @hetzner, 1428, "EUR"), 120, 25, 0.002)
      end
    end

    opts = [input: input, replay: true]
    model = [backend: "flm", model: "m1"]
    base_opts = opts ++ [eval_fun: baseline_fun, save_replay: baseline]
    assert {:ok, base} = Eval.evaluate(base_opts ++ model)
    assert base.mode == :replay
    assert %{attempted: 3, succeeded: 2, failed: 1} = base.replay
    assert base.overall.core_5_exact_count == 1
    assert_in_delta base.overall.core_5_exact_rate, 0.3333, 0.001
    assert base.overall.error_counts == %{"missing_structured_output" => 1}
    assert {:error, {:file_already_exists, ^baseline}} = Eval.evaluate(base_opts)

    candidate_fun = fn @ocr <> id, _, template ->
      assert template =~ "Extract strictly:"

      case id do
        "10" -> success(extraction(10, @swisscom, 5900), 90, 18, 0.001)
        "11" -> success(extraction(11, @anthropic, 2000), 95, 19, 0.001)
        "12" -> success(extraction(12, @hetzner, 1428), 100, 20, 0.001)
      end
    end

    candidate_opts = [eval_fun: candidate_fun, save_replay: candidate, prompt_file: prompt]
    assert {:ok, run} = Eval.evaluate(opts ++ model ++ candidate_opts)
    assert run.replay.prompt_label == "candidate_prompt.txt"
    assert run.overall.core_5_exact_count == 2
    assert run.overall.issuer_hygiene_violation_count == 0

    entries = ["Baseline=#{baseline}", "Candidate=#{candidate}", "Historical=#{input}"]
    assert {:ok, cmp} = Eval.compare(entries, output_json: output)
    assert %{shared_count: 3, baseline: "Baseline"} = cmp

    assert %{
             improved_count: 2,
             regressed_count: 1,
             improved_cases: [%{document_id: 10}, %{document_id: 11}],
             regressed_cases: [%{document_id: 12, fields: ["currency"]}],
             delta_hygiene_violations: -1
           } = Enum.find(cmp.deltas, &(&1.label == "Candidate"))

    text = Eval.format_report(cmp)
    assert text =~ "## Leaderboard (Shared Cohort)"
    assert text =~ "## Core 5/5 Exact by Split"
    assert text =~ "## Deltas vs Baseline"
    assert text =~ "Improved docs (Core 5/5): 2 | Regressed docs (Core 5/5): 1"
    decoded = Jason.decode!(File.read!(output))
    assert %{"kind" => "comparison", "shared_count" => 3} = decoded
    refute Jason.encode!(decoded) =~ "Swisscom"
  end

  test "compare rejects empty entries, duplicates, disjoint cohorts and inconsistent truth" do
    row = replay_row(1, "train", invoice("A SA", 100))
    a = %{label: "A", records: [row]}
    b = %{label: "B", records: [replay_row(2, "test", invoice("B SA", 200))]}
    duplicate = %{a | label: "Dup"}
    changed = %{b | records: [%{row | "split" => "test"}]}

    assert {:error, :empty_compare_entries} = Eval.compare([])
    assert {:error, :duplicate_compare_labels} = Eval.compare([duplicate, duplicate])
    assert {:error, {:invalid_document_ids, "A"}} = Eval.compare([%{a | records: [row, row]}])
    assert {:error, {:no_common_samples, %{"A" => %{evaluated_count: 1}}}} = Eval.compare([a, b])
    assert {:error, :inconsistent_ground_truth} = Eval.compare([a, changed])
  end

  test "compares the same challenge cohort even when challenge flags disagree" do
    row = replay_row(1, "test", invoice("Exemplum SA"))
    base = %{label: "Base", records: [%{row | "challenge_eval" => true}]}
    assert {:ok, cmp} = Eval.compare([base, %{label: "Cand", records: [row]}])
    assert Enum.map(cmp.entries, & &1.challenge.count) == [1, 1]
  end

  describe "replay preflight" do
    @describetag :tmp_dir

    setup do
      # Replay catches extractor exceptions, so a raising stub alone cannot prove zero calls.
      calls = :atomics.new(1, [])
      on_exit(fn -> assert :atomics.get(calls, 1) == 0 end)

      eval_fun = fn _, _, _ ->
        :atomics.add(calls, 1, 1)
        {:error, :should_not_run}
      end

      [opts: [replay: true, eval_fun: eval_fun], rows: [canonical(1, "train", "Exemplum SA")]]
    end

    test "rejects unknown variables before invoking the extractor", %{tmp_dir: dir, opts: opts} do
      path = Path.join(dir, "bad_prompt.txt")
      File.write!(path, "Hello {{unknown_variable}} {{ocr_markdown}}")
      rows = [canonical(1, "train", "A", 100)]

      assert {:error,
              {:invalid_prompt_template, {:missing_prompt_variables, ["unknown_variable"]}}} =
               Eval.evaluate_records(rows, [prompt_file: path] ++ opts)
    end

    test "requires double braces for OCR in the API and CLI", ctx do
      prompt = Path.join(ctx.tmp_dir, "typo_prompt.txt")
      input = Path.join(ctx.tmp_dir, "canonical.jsonl")
      File.write!(prompt, "Extract invoice fields.\nOCR:\n{ocr_markdown}\n")

      assert {:error, {:invalid_prompt_template, :missing_ocr_markdown_placeholder}} =
               Eval.evaluate_records(ctx.rows, [prompt_file: prompt] ++ ctx.opts)

      write_jsonl(input, ctx.rows)
      args = ["--input", input, "--replay", "--prompt-file", prompt]

      assert_raise Mix.Error, ~r/\{\{ocr_markdown\}\}/, fn ->
        EvalExtractor.run(args ++ ~w(--backend ollama --model extractor))
      end
    end

    test "rejects unwritable outputs and refuses to overwrite a saved replay", ctx do
      file = Path.join(ctx.tmp_dir, "not_a_dir")
      dir = Path.join(ctx.tmp_dir, "existing_dir")
      saved = Path.join(ctx.tmp_dir, "existing_replay.jsonl")
      File.write!(file, "file")
      File.mkdir_p!(dir)
      File.write!(saved, "{}\n")
      replay = fn opts -> Eval.evaluate_records(ctx.rows, ctx.opts ++ opts) end

      assert {:error, {:unwritable_path, _, :enotdir}} =
               replay.(save_replay: Path.join(file, "out.jsonl"))

      assert {:error, {:invalid_output_path, ""}} = replay.(save_replay: "")
      assert {:error, {:path_is_directory, ^dir}} = replay.(save_replay: dir, overwrite: true)
      assert {:error, {:path_is_directory, ^dir}} = replay.(output_json: dir)
      assert {:error, {:file_already_exists, ^saved}} = replay.(save_replay: saved)
    end

    test "rejects aliased inputs and outputs even with overwrite enabled", ctx do
      input = Path.join(ctx.tmp_dir, "canonical.jsonl")
      replay = Path.join(ctx.tmp_dir, "replay.jsonl")
      write_jsonl(input, ctx.rows)
      opts = [input: input] ++ ctx.opts

      assert {:error, {:aliased_output_path, :output_json, ^input}} =
               Eval.evaluate(input: input, output_json: input)

      assert {:error, {:aliased_output_path, :save_replay, ^input}} =
               Eval.evaluate(opts ++ [save_replay: input, overwrite: true])

      assert {:error, {:aliased_output_path, :output_json, ^replay}} =
               Eval.evaluate(opts ++ [save_replay: replay, output_json: replay])

      assert {:error, {:aliased_output_path, :output_json, ^input}} =
               Eval.compare(["A=#{input}"], output_json: input)

      assert File.read!(input) =~ "dataset_schema_version"
    end
  end

  @tag :tmp_dir
  test "preserves the report when the output becomes a directory mid-replay", %{tmp_dir: dir} do
    path = Path.join(dir, "becomes_dir.jsonl")
    rows = [canonical(1, "train", "Exemplum SA")]

    run = fn _, _, _ ->
      File.mkdir_p!(path)
      {:ok, extraction(1, "Exemplum SA", 1000), @flm}
    end

    assert {:error, {:post_eval_write_failed, ^path, :eisdir, report}} =
             Eval.evaluate_records(rows, replay: true, eval_fun: run, save_replay: path)

    assert report.overall.core_5_exact_count == 1
  end

  @tag :tmp_dir
  test "failed replays retain billing and finish reasons without PII", %{tmp_dir: dir} do
    path = Path.join(dir, "failed_usage.jsonl")

    rows = [
      canonical(1, "train", "Exemplum Secret AG"),
      canonical(2, "train", "Other Secret SA", 2000),
      canonical(3, "train", "Third Secret GmbH", 3000)
    ]

    truncated = usage(1000, 8192, 0.015)
    invalid = usage(500, 50, 0.002)
    errors = %{currency: ["must be a supported ISO 4217 code"]}

    run = fn @ocr <> id, _, _ ->
      case id do
        "1" -> {:error, :missing_structured_output, failure_meta(truncated, "length")}
        "2" -> {:error, {:validation_failed, errors}, failure_meta(invalid, "stop")}
        "3" -> {:error, {:llm_request_failed, %{status: 400, reason: "bad request"}}}
      end
    end

    assert {:ok, report} =
             Eval.evaluate_records(rows, replay: true, eval_fun: run, save_replay: path)

    assert report.overall.failed == 3
    assert report.overall.core_5_exact_rate == 0.0
    assert %{total_input_tokens: 1500, total_output_tokens: 8242} = report.operational
    assert_in_delta report.operational.total_cost, 0.017, 1.0e-6

    [first, second, third] = for line <- File.stream!(path), do: Jason.decode!(line)["meta"]
    assert %{"usage" => ^truncated, "finish_reason" => "length"} = first
    assert %{"usage" => ^invalid, "finish_reason" => "stop"} = second
    assert third["usage"] == nil
    assert third["finish_reason"] == nil

    text = assert_private_report(report, ["Exemplum Secret", "Other Secret", "Third Secret"])
    assert text =~ "in=1500"
    assert text =~ "out=8242"
    assert text =~ "$0.0170"
    assert text =~ "finish_reason=length"
  end

  test "logs the exception module and document ID but not the exception message" do
    rows = [canonical(42, "train", "Private Secret SA")]
    run = fn _, _, _ -> raise ArgumentError, "contains Private Secret SA" end

    log =
      capture_log(fn ->
        assert {:ok, report} = Eval.evaluate_records(rows, replay: true, eval_fun: run)
        assert report.overall.error_counts == %{"eval_exception" => 1}
      end)

    assert log =~ "ArgumentError"
    assert log =~ "document_id=42"
    refute log =~ "Private Secret SA"
  end

  @tag :tmp_dir
  test "CLI supports --dump-prompt, --input and --compare", %{tmp_dir: dir} do
    prompt = Path.join(dir, "default_prompt.txt")
    input = Path.join(dir, "canonical.jsonl")
    output = Path.join(dir, "report.json")
    dump = fn -> EvalExtractor.run(["--dump-prompt", prompt]) end
    assert capture_io(dump) =~ "Wrote default extract-invoice prompt template"
    assert File.read!(prompt) =~ "{{ocr_markdown}}"
    assert_raise Mix.Error, ~r/refusing to overwrite/, dump

    write_jsonl(input, [canonical(1, "train", @swisscom, 5900)])
    text = capture_io(fn -> EvalExtractor.run(["--input", input, "--output-json", output]) end)
    assert text =~ "Invoice Extractor Eval (offline)"
    assert text =~ "100.0%"
    assert File.exists?(output)

    args = ["--compare", "RunA=#{input}", "--compare", "RunB=#{input}"]
    comparison = capture_io(fn -> EvalExtractor.run(args) end)
    assert comparison =~ "Invoice Extractor Comparison"
    assert comparison =~ "RunA"
    assert comparison =~ "RunB"
  end

  describe "multi-run replay (--runs)" do
    @tag :tmp_dir
    test "runs interleaved passes, reports stability/flaky docs, reloads offline, and compares",
         %{
           tmp_dir: dir
         } do
      records = [
        canonical(1, "train", @swisscom, 5900),
        canonical(2, "validation", "Acme AG", 1200, challenge: true),
        canonical(3, "train", "Beta SA", 2500)
      ]

      {:ok, state} = Agent.start_link(fn -> {[], %{}} end)
      on_exit(fn -> if Process.alive?(state), do: Agent.stop(state) end)

      eval_fun = fn markdown, _hint, _prompt ->
        doc_id = markdown |> String.replace(@ocr, "") |> String.to_integer()

        attempt =
          Agent.get_and_update(state, fn {order, counts} ->
            n = Map.get(counts, doc_id, 0) + 1
            {n, {order ++ [doc_id], Map.put(counts, doc_id, n)}}
          end)

        case {doc_id, attempt} do
          {1, _} ->
            success(extraction(1, @swisscom, 5900), 100, 20, 0.001)

          {2, 2} ->
            success(extraction(2, "Acme AG", 1200), 100, 20, 0.001)

          {2, _} ->
            success(%{extraction(2, "Acme AG", 1200) | invoice_number: nil}, 100, 20, 0.001)

          {3, _} ->
            success(%{extraction(3, "Beta SA", 9999) | issuer: "Wrong AG"}, 100, 20, 0.001)
        end
      end

      saved = Path.join(dir, "multi_run.jsonl")

      assert {:ok, report} =
               Eval.evaluate_records(records,
                 replay: true,
                 runs: 3,
                 concurrency: 1,
                 eval_fun: eval_fun,
                 save_replay: saved
               )

      {order, _} = Agent.get(state, & &1)
      assert order == [1, 2, 3, 1, 2, 3, 1, 2, 3]
      assert report.replay.runs == 3
      assert report.replay.attempted == 9
      assert report.overall.count == 9
      assert length(report.cases) == 2

      s = report.stability
      assert s.runs == 3
      assert s.docs_per_run == 3
      assert s.pass_all_core_5_count == 1
      assert s.pass_any_core_5_count == 2
      assert s.flaky_count == 1

      assert [%{document_id: 2, pass_count: 1, runs: 3, failed_fields: ["invoice_number"]}] =
               s.flaky_cases

      assert s.core_5_exact.min < s.core_5_exact.max
      assert length(s.per_run) == 3

      text = assert_private_report(report, [@swisscom, "Acme AG", "Beta SA", "Wrong AG"])
      assert text =~ "runs=3"
      assert text =~ "## Stability (3 runs x 3 docs)"
      assert text =~ "pass^3="
      assert text =~ "pass@3="
      assert text =~ "### Flaky Documents"

      json = Eval.to_json_map(report)
      assert json["replay"]["runs"] == 3
      assert json["stability"]["runs"] == 3
      assert json["stability"]["flaky_count"] == 1

      # Reloading the saved multi-run replay offline reproduces identical stability.
      assert {:ok, reloaded} = Eval.evaluate(input: saved)
      assert reloaded.stability == report.stability
      assert reloaded.overall == report.overall

      # Comparing a 1-run baseline against a 3-run saved replay works seamlessly.
      baseline = Path.join(dir, "baseline.jsonl")

      write_jsonl(baseline, [
        canonical(1, "train", @swisscom, 5900),
        canonical(2, "validation", "Acme AG", 1200, prediction: %{"invoice_number" => nil}),
        canonical(3, "train", "Beta SA", 2500)
      ])

      assert {:ok, cmp} = Eval.compare(["Base=#{baseline}", "Multi=#{saved}"])
      assert cmp.shared_count == 3
      [base_entry, multi_entry] = cmp.entries
      assert base_entry.runs == 1
      assert base_entry.stability == nil
      assert multi_entry.runs == 3
      assert multi_entry.stability.flaky_count == 1

      [delta] = cmp.deltas
      assert delta.improved_count == 1
      assert delta.regressed_count == 1
      cmp_text = assert_private_report(cmp, [@swisscom, "Acme AG", "Beta SA", "Wrong AG"])
      assert cmp_text =~ "## Stability (Multi-Run Entries)"
    end

    @tag :tmp_dir
    test "rejects invalid --runs, --runs > 1 without --replay, and mismatched run cohorts", %{
      tmp_dir: dir
    } do
      rows = [canonical(1, "train", @swisscom, 5900)]
      noop = fn _, _, _ -> flunk("must not invoke extractor") end

      assert {:error, {:invalid_runs, 0}} =
               Eval.evaluate_records(rows, replay: true, runs: 0, eval_fun: noop)

      assert {:error, {:invalid_runs, 11}} =
               Eval.evaluate_records(rows, replay: true, runs: 11, eval_fun: noop)

      assert {:error, :runs_requires_replay} = Eval.evaluate_records(rows, runs: 3)

      input = Path.join(dir, "canonical.jsonl")
      write_jsonl(input, rows)

      assert_raise Mix.Error, ~r/--runs > 1 requires --replay/, fn ->
        EvalExtractor.run(["--input", input, "--runs", "3"])
      end

      t1 = invoice("Acme AG", 1000)
      t2 = invoice("Beta SA", 2000)

      bad_multi = [
        Map.put(replay_row(1, "train", t1), "run", 1),
        Map.put(replay_row(2, "train", t2), "run", 1),
        Map.put(replay_row(1, "train", t1), "run", 2)
      ]

      assert {:error, {:inconsistent_run_cohorts, "Broken"}} =
               Eval.compare([
                 %{label: "Base", records: [replay_row(1, "train", t1)]},
                 %{label: "Broken", records: bad_multi}
               ])
    end

    test "rejects duplicate/missing document_ids, partial offline cohorts, and non-integer run ids" do
      noop = fn _, _, _ -> flunk("must not invoke extractor") end

      dup_canonical = [
        canonical(1, "train", @swisscom, 5900),
        canonical(1, "train", @swisscom, 5900)
      ]

      assert {:error, {:invalid_document_ids, "in-memory"}} =
               Eval.evaluate_records(dup_canonical, replay: true, runs: 2, eval_fun: noop)

      assert {:error, {:invalid_document_ids, "in-memory"}} =
               Eval.evaluate_records(dup_canonical)

      t1 = invoice("Acme AG", 1000)
      t2 = invoice("Beta SA", 2000)

      partial_offline = [
        Map.put(replay_row(1, "train", t1), "run", 1),
        Map.put(replay_row(2, "train", t2), "run", 1),
        Map.put(replay_row(1, "train", t1), "run", 2)
      ]

      assert {:error, {:inconsistent_run_cohorts, "in-memory"}} =
               Eval.evaluate_records(partial_offline)

      for bad_run <- ["1", 0, -1, 1.5, true] do
        bad_rows = [
          Map.put(replay_row(1, "train", t1), "run", bad_run),
          Map.put(replay_row(1, "train", t1), "run", 2)
        ]

        assert {:error, {:invalid_run_id, ^bad_run}} = Eval.evaluate_records(bad_rows)

        assert {:error, {:invalid_run_id, ^bad_run}} =
                 Eval.compare([
                   %{label: "Base", records: [replay_row(1, "train", t1)]},
                   %{label: "Bad", records: bad_rows}
                 ])
      end
    end

    test "completes each replay pass sequentially before starting the next pass (no overlap)" do
      records = [canonical(1, "train", @swisscom, 5900)]

      {:ok, tracker} =
        Agent.start_link(fn ->
          %{in_flight: 0, max_in_flight: 0, started_before_done: 0, done: 0}
        end)

      on_exit(fn -> if Process.alive?(tracker), do: Agent.stop(tracker) end)

      eval_fun = fn _md, _hint, _prompt ->
        Agent.update(tracker, fn s ->
          in_flight = s.in_flight + 1

          %{
            s
            | in_flight: in_flight,
              max_in_flight: max(s.max_in_flight, in_flight),
              started_before_done:
                if(s.done == 0, do: s.started_before_done + 1, else: s.started_before_done)
          }
        end)

        Process.sleep(40)

        Agent.update(tracker, fn s ->
          %{s | in_flight: s.in_flight - 1, done: s.done + 1}
        end)

        success(extraction(1, @swisscom, 5900), 100, 20, 0.001)
      end

      assert {:ok, report} =
               Eval.evaluate_records(records,
                 replay: true,
                 runs: 2,
                 concurrency: 2,
                 eval_fun: eval_fun
               )

      assert report.replay.attempted == 2
      stats = Agent.get(tracker, & &1)
      assert stats.max_in_flight == 1
      assert stats.started_before_done == 1
      assert stats.done == 2
    end
  end

  defp assert_private_report(report, secrets) do
    text = Eval.format_report(report)
    json = Jason.encode!(Eval.to_json_map(report))

    for secret <- ["Invoice OCR markdown" | secrets] do
      refute text =~ secret
      refute json =~ secret
    end

    text
  end

  defp usage(input, output, cost),
    do: %{"input_tokens" => input, "output_tokens" => output, "total_cost" => cost}

  defp success(data, input, output, cost) do
    {:ok, data, Map.put(@flm, "usage", usage(input, output, cost))}
  end

  defp failure_meta(usage, reason) do
    %{
      "extractor_backend" => "nousresearch",
      "extractor_model" => "qwen/qwen4-35b-a3b",
      "usage" => usage,
      "finish_reason" => reason
    }
  end

  defp extraction(id, issuer, cents, currency \\ "CHF") do
    %ExtractedData{
      amount_to_pay_cents: cents,
      currency: currency,
      invoice_date: "2026-09-01",
      invoice_number: "INV-#{id}",
      issuer: issuer,
      reason_for_payment: "Monthly service"
    }
  end

  defp invoice(issuer, cents \\ 1000), do: fields(extraction(1, issuer, cents))

  defp fields(data) do
    Map.new(Map.from_struct(data), fn {key, value} -> {Atom.to_string(key), value} end)
  end

  defp invoice_without_reason(issuer) do
    %{
      invoice(issuer)
      | "invoice_date" => "2026-01-02",
        "invoice_number" => "A-1",
        "reason_for_payment" => nil
    }
  end

  defp canonical(id, split, issuer, cents \\ 1000, opts \\ []) do
    truth = fields(extraction(id, issuer, cents, Keyword.get(opts, :currency, "CHF")))
    ocr = %{"markdown" => @ocr <> to_string(id)}

    extraction = %{
      "model" => "qwen/qwen4-35b-a3b",
      "backend" => "nousresearch",
      "prompt_name" => "extract-invoice",
      "prompt_version" => 3,
      "latency_s" => 1.2,
      "output" => Map.merge(truth, Keyword.get(opts, :prediction, %{})),
      "usage" => %{"input_tokens" => 500, "output_tokens" => 60},
      "cost" => 0.0005
    }

    %{
      "dataset_schema_version" => 1,
      "document_id" => id,
      "inputs" => %{"currency_hint" => "CHF", "ocr" => ocr},
      "ground_truth" => %{
        "extracted_faithful" => truth,
        "booked_values" => truth,
        "field_diff" => []
      },
      "label" => %{
        "quality" => "gold_reviewed",
        "review_status" => "approved",
        "ocr_faithful" => Keyword.get(opts, :ocr_faithful, true)
      },
      "grouping" => %{"split" => split, "challenge_eval" => Keyword.get(opts, :challenge, false)},
      "processing_runs" => [%{"status" => "success", "extraction" => extraction}]
    }
  end

  defp replay_row(doc_id, split, truth) do
    %{
      "record_type" => "extractor_eval_v1",
      "document_id" => doc_id,
      "split" => split,
      "challenge_eval" => false,
      "ocr_faithful" => true,
      "ground_truth" => truth,
      "prediction" => truth,
      "status" => "ok",
      "error" => nil,
      "meta" => %{"latency_ms" => 50}
    }
  end

  defp write_jsonl(path, rows) do
    File.write!(path, Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n")
  end
end
