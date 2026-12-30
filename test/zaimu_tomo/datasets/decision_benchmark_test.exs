defmodule ZaimuTomo.Datasets.DecisionBenchmarkTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.ZaimuTomo.Dataset.SweepDecision
  alias ZaimuTomo.Datasets.DecisionBenchmark
  alias ZaimuTomo.DecisionSpec

  describe "parse_spec/1" do
    test "parses provider:model and @input_mode combinations including Cloudflare @cf IDs" do
      assert {:ok, s1} = DecisionBenchmark.parse_spec("google:gemini-decision-2@pdf")
      assert s1.provider == :google
      assert s1.model == "gemini-decision-2"
      assert s1.input_mode == :pdf
      assert s1.label == "google:gemini-decision-2@pdf"

      assert {:ok, s2} = DecisionBenchmark.parse_spec("google:gemini-decision-2@document")
      assert s2.input_mode == :document

      assert {:ok, s3} = DecisionBenchmark.parse_spec("openrouter:google/gemini-decision-2")
      assert s3.provider == :openrouter
      assert s3.model == "google/gemini-decision-2"
      assert s3.input_mode == :ocr

      assert {:ok, s4} = DecisionBenchmark.parse_spec("cloudflare:@cf/zai-org/clef-2")
      assert s4.provider == :cloudflare
      assert s4.model == "@cf/zai-org/clef-2"
      assert s4.input_mode == :ocr

      assert {:ok, s5} = DecisionBenchmark.parse_spec("openai")
      assert s5.provider == :openai
      assert s5.model == "gpt-6-luna"
      assert s5.input_mode == :ocr
    end

    test "rejects invalid specs and unsupported provider input modes" do
      assert {:error, {:unsupported_input_mode, :typesafe, :pdf}} =
               DecisionBenchmark.parse_spec("typesafe:jev-latest@pdf")

      assert {:error, {:invalid_spec, ""}} = DecisionBenchmark.parse_spec("")

      assert {:error, {:invalid_provider, "unknown"}} =
               DecisionBenchmark.parse_spec("unknown:model")
    end
  end

  describe "compare/2 leak-free calibration and reporting" do
    @tag :tmp_dir
    test "calibrates threshold on train+validation and evaluates held-out test at that locked threshold",
         %{tmp_dir: tmp_dir} do
      model_a_path = Path.join(tmp_dir, "model_a.jsonl")
      model_b_path = Path.join(tmp_dir, "model_b.jsonl")
      output_json = Path.join(tmp_dir, "bench.json")

      # On train+validation, 0.30 separates positives cleanly (pos=0.35, neg=0.20).
      # On test, 0.30 has 1 FP (neg=0.50), whereas 0.70 would look better if leaked.
      model_a_rows = [
        eval_row("tr-1", "train", true, 0.35, "verified", 30, {100, 10, 0.01}),
        eval_row("va-1", "validation", false, 0.20, "verified", 40, {100, 10, 0.01}),
        eval_row("te-1", "test", true, 0.75, "verified", 50, {100, 10, 0.01}),
        eval_row("te-2", "test", false, 0.50, "needs_review", 60, {120, 12, 0.02})
      ]

      model_b_rows = [
        eval_row("tr-1", "train", true, 0.85, "verified", 20, {80, 8, 0.005}),
        eval_row("va-1", "validation", false, 0.10, "verified", 25, {80, 8, 0.005}),
        eval_row("te-1", "test", true, 0.90, "verified", 30, {80, 8, 0.005}),
        eval_row("te-2", "test", false, 0.10, "needs_review", 35, {80, 8, 0.005})
      ]

      write_jsonl(model_a_path, model_a_rows)
      write_jsonl(model_b_path, model_b_rows)

      assert {:ok, report} =
               DecisionBenchmark.compare(
                 ["ModelA=#{model_a_path}", "ModelB=#{model_b_path}"],
                 thresholds: [0.25, 0.30, 0.60, 0.70],
                 output_json: output_json
               )

      entry_a = Enum.find(report.entries, &(&1.label == "ModelA"))
      entry_b = Enum.find(report.entries, &(&1.label == "ModelB"))

      assert entry_a.threshold_source == :train_validation
      assert entry_a.locked_threshold == 0.30
      assert entry_a.test.tp == 1
      assert entry_a.test.fp == 1
      assert entry_a.test.fn_count == 0
      assert entry_a.operational.latency_p50_ms == 50
      assert entry_a.operational.avg_input_tokens == 105.0
      assert_in_delta entry_a.operational.total_cost, 0.05, 1.0e-6

      assert entry_b.threshold_source == :train_validation
      assert entry_b.test.fp == 0
      assert hd(report.entries).label == "ModelB"

      assert {:ok, pinned_report} =
               DecisionBenchmark.compare(
                 ["ModelA@0.60=#{model_a_path}"],
                 thresholds: [0.30, 0.70]
               )

      pinned_a = hd(pinned_report.entries)
      assert pinned_a.threshold_source == :pinned
      assert pinned_a.locked_threshold == 0.60
      assert pinned_a.test.fp == 0

      markdown = DecisionBenchmark.format_report(report)
      assert markdown =~ "## Held-Out Test Leaderboard"
      assert markdown =~ "| ModelA | 0.30 | train_validation |"
      assert markdown =~ "| Prod LLM Verifier |"
      assert markdown =~ "## Operational Metrics"

      decoded_json = output_json |> File.read!() |> Jason.decode!()
      assert decoded_json["leaderboard_split"] == "test"
      assert length(decoded_json["entries"]) == 2
    end

    @tag :tmp_dir
    test "never tunes against test when calibration has no positives", %{tmp_dir: dir} do
      path = Path.join(dir, "test.jsonl")
      train = eval_row("tr", "train", false, 0.10, "verified", 15, {50, 5, nil})
      test = eval_row("te", "test", true, 0.45, "verified", 20, {50, 5, nil})

      for rows <- [[train, test], [test]] do
        write_jsonl(path, rows)

        assert {:error, {:pin_threshold_required, "OnlyTest"}} =
                 DecisionBenchmark.compare(["OnlyTest=#{path}"], thresholds: [0.30, 0.60])
      end

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          SweepDecision.run(["--compare", "OnlyTest@0.60=#{path}"])
        end)

      assert output =~ "OnlyTest"
      assert output =~ "0.60"
    end

    test "rejects duplicate documents, conflicting truth and mixed models" do
      row = eval_row("a", "test", true, 0.7, "verified", 10, {50, 5, nil})
      entry = %{label: "a", records: [row], threshold: 0.5}
      other = %{row | "document_id" => "b"}
      mixed = put_in(other, ["baseline_jev", "model"], "m2")

      assert {:error, {:invalid_document_ids, "a"}} =
               DecisionBenchmark.compare([%{entry | records: [row, row]}])

      assert {:error, {:mixed_replay, "a"}} =
               DecisionBenchmark.compare([%{entry | records: [row, mixed]}])

      assert {:error, {:no_common_samples, counts}} =
               DecisionBenchmark.compare([entry, %{entry | label: "b", records: [other]}])

      assert counts["b"].evaluated_count == 1

      assert {:error, :inconsistent_ground_truth} =
               DecisionBenchmark.compare([
                 entry,
                 %{entry | label: "b", records: [%{row | "split" => "train"}]}
               ])
    end
  end

  describe "run_specs/2" do
    test "rejects overlapping calibration and evaluation before replay" do
      assert {:error, :overlapping_splits} =
               DecisionBenchmark.run_specs(["google"], tune_splits: "train,test")
    end

    @tag :tmp_dir
    test "partial replays discard prior predictions even after saving", %{tmp_dir: dir} do
      train = eval_row("tr", "train", true, 0.35, "verified", 10, {50, 5, nil})
      test = %{train | "split" => "test", "document_id" => "te"}
      shadow = %{test["baseline_jev"] | "model" => "jev-1.14.0", "provider" => "typesafe"}

      opts = [
        records: [train, test],
        splits: "test",
        focus_threshold: 0.5,
        replay_fun: fn _, _, _ -> {:ok, shadow} end
      ]

      assert {:error, {:pin_threshold_required, _}} =
               DecisionBenchmark.run_specs(["typesafe"], Keyword.delete(opts, :focus_threshold))

      assert {:ok, %{entries: [%{path: nil}]}} = DecisionBenchmark.run_specs(["typesafe"], opts)

      assert {:ok, %{entries: [entry]}} =
               DecisionBenchmark.run_specs(["typesafe"], [save_dir: dir] ++ opts)

      assert entry.models == ["jev-1.14.0"]
      assert entry.tune.evaluated_count == 0
      assert entry.test.evaluated_count == 1

      assert is_nil(
               entry.path
               |> File.stream!()
               |> Enum.at(0)
               |> Jason.decode!()
               |> Map.get("baseline_jev")
             )

      assert {:ok, %{entries: [^entry]}} =
               DecisionBenchmark.compare(["#{entry.label}@0.5=#{entry.path}"])
    end

    @tag :tmp_dir
    test "executes OCR and PDF specs cleanly and persists saved replays under save_dir", %{
      tmp_dir: tmp_dir
    } do
      docs_dir = Path.join(tmp_dir, "docs")
      save_dir = Path.join(tmp_dir, "saved")
      File.mkdir_p!(Path.join(docs_dir, "documents"))
      File.write!(Path.join(docs_dir, "documents/r1.pdf"), "%PDF-1.4\n%%EOF")

      rows =
        [
          eval_row("tr-1", "train", true, 0.10, "verified", 10, {50, 5, nil}),
          eval_row("te-1", "test", false, 0.10, "verified", 10, {50, 5, nil})
        ]
        |> Enum.with_index(1)
        |> Enum.map(fn {row, idx} ->
          row
          |> Map.put("s3_key", if(idx == 1, do: "documents/r1.pdf", else: "documents/r2.png"))
          |> Map.put("mime_type", if(idx == 1, do: "application/pdf", else: "image/png"))
        end)

      replay_fun = fn spec, _input, _candidate, _currency ->
        prob = if spec.provider == :google, do: 0.8, else: 0.6

        opts = [
          prompt_version: DecisionSpec.prompt_version(spec.input_mode),
          provider: to_string(spec.provider),
          input_mode: to_string(spec.input_mode),
          latency_ms: 25
        ]

        {:ok,
         DecisionSpec.compose_shadow_result(
           spec.model,
           %{"amount_to_pay_cents" => prob},
           0.5,
           %{input_tokens: 60, output_tokens: 0},
           opts
         )}
      end

      assert {:ok, report} =
               DecisionBenchmark.run_specs(
                 ["typesafe:jev-latest", "google:gemini-decision-2@pdf"],
                 records: rows,
                 documents_dir: docs_dir,
                 save_dir: save_dir,
                 thresholds: [0.40, 0.70],
                 replay_fun: replay_fun
               )

      assert length(report.entries) == 2
      pdf_entry = Enum.find(report.entries, &(&1.label == "google:gemini-decision-2@pdf"))
      assert pdf_entry.providers == ["google"]
      assert pdf_entry.input_modes == ["pdf"]
      assert pdf_entry.operational.document_skips == %{non_pdf_document: 1}
      assert File.exists?(pdf_entry.path)
      assert String.starts_with?(pdf_entry.path, save_dir)
      assert is_nil(report.leaderboard_split)
      assert Enum.all?(report.entries, &(&1.combined.evaluated_count == 1))
      assert Enum.sort(Enum.map(report.entries, & &1.operational.evaluated_count)) == [1, 2]
      saved = Enum.map(report.entries, &Map.take(&1, [:label, :path]))
      assert {:ok, offline} = DecisionBenchmark.compare(saved, thresholds: [0.40, 0.70])
      assert offline.entries == report.entries
    end
  end

  describe "automation economics comparison and cost-based calibration/ranking" do
    @tag :tmp_dir
    test "computes cost per correctly automated invoice, supports cost ranking/calibration, and exposes failure cost",
         %{tmp_dir: tmp_dir} do
      specialized_path = Path.join(tmp_dir, "specialized.jsonl")
      reasoning_path = Path.join(tmp_dir, "reasoning.jsonl")
      output_json = Path.join(tmp_dir, "econ_compare.json")

      # Shared classification cohort (scored_ids): tr-1..3, te-1..4.
      # Shared economic cohort (economic_ids): tr-1..3, te-1..5 (includes te-5 where Specialized fails).
      # Specialized model: $0.0005/call, 2 FPs on test + 1 verification_failed on te-5 (TN=1) -> high human review cost
      # Reasoning model: $0.02/call + 1 retry on te-2, 0 FPs on test (TN=4) -> lower $/Auto
      specialized_rows = [
        econ_row("tr-1", "train", true, 0.70, "rejected", 0.0005, 1),
        econ_row("tr-2", "train", false, 0.20, "verified", 0.0005, 1),
        econ_row("tr-3", "train", false, 0.25, "verified", 0.0005, 1),
        econ_row("te-1", "test", true, 0.80, "rejected", 0.0005, 1),
        econ_row("te-2", "test", false, 0.65, "verified", 0.0005, 1),
        econ_row("te-3", "test", false, 0.60, "verified", 0.0005, 1),
        econ_row("te-4", "test", false, 0.10, "verified", 0.0005, 1),
        failed_econ_row("te-5", "test", false, 0.0005, 2)
      ]

      reasoning_rows = [
        econ_row("tr-1", "train", true, 0.85, "rejected", 0.02, 1),
        econ_row("tr-2", "train", false, 0.10, "verified", 0.02, 1),
        econ_row("tr-3", "train", false, 0.15, "verified", 0.02, 1),
        econ_row("te-1", "test", true, 0.90, "rejected", 0.02, 1),
        econ_row("te-2", "test", false, 0.10, "verified", 0.02, 2),
        econ_row("te-3", "test", false, 0.15, "verified", 0.02, 1),
        econ_row("te-4", "test", false, 0.05, "verified", 0.02, 1),
        econ_row("te-5", "test", false, 0.10, "verified", 0.02, 1)
      ]

      write_jsonl(specialized_path, specialized_rows)
      write_jsonl(reasoning_path, reasoning_rows)

      assert {:ok, report} =
               DecisionBenchmark.compare(
                 ["Specialized=#{specialized_path}", "Reasoning=#{reasoning_path}"],
                 thresholds: [0.30, 0.50, 0.75],
                 human_review_cost: 1.50,
                 ocr_cost_per_page: 0.001,
                 extraction_cost: 0.005,
                 model_price: "prod_verifier=0.01",
                 calibrate_by: :cost,
                 min_recall: 1.0,
                 rank_by: :cost,
                 output_json: output_json
               )

      assert report.calibrate_by == :cost
      assert report.rank_by == :cost
      assert [%{label: "Reasoning"} = win, %{label: "Specialized"} = lose] = report.entries

      # Classification leaderboard keeps the 4-invoice successful intersection (te-1..te-4)
      assert win.test.evaluated_count == 4
      assert lose.test.evaluated_count == 4

      # Held-out economics uses the 5-invoice eligible intersection (te-1..te-5):
      # Reasoning: TP=1, FP=0, TN=4. Ext+OCR = 5*(0.005+0.002)=0.035, Verif = 5*0.02=0.10,
      # Retry = 1*0.02=0.02, Review = 1*1.50=1.50 -> Total = 1.655, $/Auto = 1.655 / 4
      assert win.test.economics.invoice_count == 5
      assert win.test.economics.correctly_automated_count == 4
      assert win.test.economics.verification_retries == 1
      assert_in_delta win.test.economics.extraction_cost, 0.035, 1.0e-6
      assert_in_delta win.test.economics.verification_cost, 0.10, 1.0e-6
      assert_in_delta win.test.economics.retry_cost, 0.02, 1.0e-6
      assert_in_delta win.test.economics.human_review_cost, 1.5, 1.0e-6
      assert_in_delta win.test.economics.total_cost, 1.655, 1.0e-6
      assert_in_delta win.test.economics.cost_per_correctly_automated, 1.655 / 4, 1.0e-5

      # Specialized: TP=1, FP=2, TN=1, verification_failed=1 -> Review = 4*1.50 = 6.00
      assert lose.test.economics.invoice_count == 5
      assert lose.test.economics.correctly_automated_count == 1
      assert lose.test.economics.verification_failed_count == 1
      assert lose.test.economics.cost_per_correctly_automated > 6.0

      # Operational economics also exposes Specialized's te-5 failure
      assert lose.operational.failures == 1
      assert lose.operational.economics.verification_failed_count == 1
      assert win.operational.verification_retries == 1

      # Prod LLM Verifier baseline evaluates economics on the same 5-invoice eligible cohort
      assert report.verifier_baseline.economics.invoice_count == 5
      assert report.verifier_baseline.economics.correctly_automated_count == 4
      assert_in_delta report.verifier_baseline.economics.verification_cost, 0.05, 1.0e-6

      markdown = DecisionBenchmark.format_report(report)
      assert markdown =~ "## Automation Economics (Held-Out Test)"

      assert markdown =~
               "| Model | Thresh | Auto | Auto% | Review% | Esc | Ext $ | Verif $ | Retry $ | Review $ | Total $ | $/Inv | $/Auto | Priced |"

      assert markdown =~ "| Prod LLM Verifier | - | 4/5 |"
      assert markdown =~ "E:5/5 V:5/5"
      assert markdown =~ "All-In $/Auto"

      decoded = output_json |> File.read!() |> Jason.decode!()
      assert decoded["calibrate_by"] == "cost"
      assert decoded["rank_by"] == "cost"
      assert decoded["cost_model"]["human_review_cost"] == 1.5
      assert is_number(decoded["verifier_baseline"]["economics"]["cost_per_correctly_automated"])

      cli_output =
        ExUnit.CaptureIO.capture_io(fn ->
          SweepDecision.run([
            "--compare",
            "Specialized=#{specialized_path}",
            "--compare",
            "Reasoning=#{reasoning_path}",
            "--thresholds",
            "0.30,0.50,0.75",
            "--human-review-cost",
            "1.5",
            "--ocr-cost-per-page",
            "0.001",
            "--extraction-cost",
            "0.005",
            "--model-price",
            "prod_verifier=0.01",
            "--calibrate-by",
            "cost",
            "--min-recall",
            "1.0",
            "--rank-by",
            "cost"
          ])
        end)

      assert cli_output =~ "## Automation Economics (Held-Out Test)"
      assert cli_output =~ "Reasoning"
    end

    @tag :tmp_dir
    test "ranks steady model ahead of flaky model whose verification failures fall back to human review",
         %{tmp_dir: tmp_dir} do
      flaky_path = Path.join(tmp_dir, "flaky.jsonl")
      steady_path = Path.join(tmp_dir, "steady.jsonl")

      # Two test invoices, both clean:
      # - Flaky: $0.001/call on te-1 (TN), fails on te-2 ($0.001 + $1.00 human review) -> all-in $1.022 / 1 TN = $1.022
      # - Steady: $0.020/call on te-1 & te-2 (TN=2) -> all-in $0.060 / 2 TN = $0.030
      flaky_rows = [
        econ_row("te-1", "test", false, 0.10, "verified", 0.001, 1),
        failed_econ_row("te-2", "test", false, 0.001, 1)
      ]

      steady_rows = [
        econ_row("te-1", "test", false, 0.10, "verified", 0.020, 1),
        econ_row("te-2", "test", false, 0.10, "verified", 0.020, 1)
      ]

      write_jsonl(flaky_path, flaky_rows)
      write_jsonl(steady_path, steady_rows)

      assert {:ok, report} =
               DecisionBenchmark.compare(
                 ["Flaky@0.5=#{flaky_path}", "Steady@0.5=#{steady_path}"],
                 human_review_cost: 1.0,
                 extraction_cost: 0.010,
                 rank_by: :cost
               )

      assert [%{label: "Steady"} = winner, %{label: "Flaky"} = loser] = report.entries
      assert winner.test.economics.invoice_count == 2
      assert loser.test.economics.invoice_count == 2
      assert loser.test.economics.verification_failed_count == 1
      assert_in_delta winner.test.economics.cost_per_correctly_automated, 0.030, 1.0e-6
      assert_in_delta loser.test.economics.cost_per_correctly_automated, 1.022, 1.0e-6
    end

    @tag :tmp_dir
    test "never ranks an unpriced model ahead of a priced model and rejects incomplete pricing in cost calibration",
         %{tmp_dir: tmp_dir} do
      missing_path = Path.join(tmp_dir, "missing_usage.jsonl")
      known_path = Path.join(tmp_dir, "known_price.jsonl")

      # Identical predictions; MissingUsage has no recorded usage/cost while token pricing is configured
      missing_rows = [
        eval_row("tr-1", "train", true, 0.90, "rejected", 20, {nil, nil, nil})
        |> Map.put("page_count", 1)
        |> put_in(["baseline_jev", "usage"], %{}),
        eval_row("te-1", "test", false, 0.10, "verified", 20, {nil, nil, nil})
        |> Map.put("page_count", 1)
        |> put_in(["baseline_jev", "usage"], %{})
      ]

      known_rows = [
        econ_row("tr-1", "train", true, 0.90, "rejected", 0.010, 1) |> Map.put("page_count", 1),
        econ_row("te-1", "test", false, 0.10, "verified", 0.010, 1) |> Map.put("page_count", 1)
      ]

      write_jsonl(missing_path, missing_rows)
      write_jsonl(known_path, known_rows)

      assert {:ok, ranked} =
               DecisionBenchmark.compare(
                 ["MissingUsage@0.5=#{missing_path}", "KnownPrice@0.5=#{known_path}"],
                 extraction_cost: 0.010,
                 model_price: "MissingUsage=1.0/2.0",
                 rank_by: :cost
               )

      assert [%{label: "KnownPrice"} = priced, %{label: "MissingUsage"} = unpriced] =
               ranked.entries

      assert priced.test.economics.pricing_complete? == true
      assert_in_delta priced.test.economics.cost_per_correctly_automated, 0.020, 1.0e-6

      assert unpriced.test.economics.pricing_complete? == false
      assert unpriced.test.economics.cost_coverage.verification_priced == 0
      assert is_nil(unpriced.test.economics.cost_per_correctly_automated)

      markdown = DecisionBenchmark.format_report(ranked)
      assert markdown =~ "E:1/1 V:0/1"
      assert markdown =~ "unpriced"

      assert {:error, {:incomplete_pricing, "MissingUsage"}} =
               DecisionBenchmark.compare(
                 ["MissingUsage=#{missing_path}", "KnownPrice=#{known_path}"],
                 thresholds: [0.30, 0.50],
                 extraction_cost: 0.010,
                 model_price: "MissingUsage=1.0/2.0",
                 calibrate_by: :cost,
                 min_recall: 1.0
               )
    end

    @tag :tmp_dir
    test "keeps production baseline invariant to argument order and rejects conflicting economic provenance",
         %{tmp_dir: tmp_dir} do
      a_path = Path.join(tmp_dir, "a.jsonl")
      b_path = Path.join(tmp_dir, "b.jsonl")
      mismatch_path = Path.join(tmp_dir, "mismatch.jsonl")

      shared_ext = %{"attempts" => 1, "cost" => 0.05}

      shared_verif = %{
        "status" => "verified",
        "field_issues" => [],
        "attempts" => 1,
        "cost" => 0.04
      }

      row_a =
        econ_row("te-1", "test", false, 0.10, "verified", 0.001, 1)
        |> Map.put("baseline_extraction", shared_ext)
        |> Map.put("baseline_verifier", shared_verif)

      row_b =
        econ_row("te-1", "test", false, 0.10, "verified", 0.002, 1)
        |> Map.put("baseline_extraction", shared_ext)
        |> Map.put("baseline_verifier", shared_verif)

      row_mismatch =
        row_b
        |> Map.put("baseline_extraction", %{"attempts" => 1, "cost" => 0.90})

      write_jsonl(a_path, [row_a])
      write_jsonl(b_path, [row_b])
      write_jsonl(mismatch_path, [row_mismatch])

      assert {:ok, ab} =
               DecisionBenchmark.compare(
                 ["A@0.5=#{a_path}", "B@0.5=#{b_path}"],
                 rank_by: :cost
               )

      assert {:ok, ba} =
               DecisionBenchmark.compare(
                 ["B@0.5=#{b_path}", "A@0.5=#{a_path}"],
                 rank_by: :cost
               )

      assert ab.verifier_baseline.economics.cost_per_correctly_automated ==
               ba.verifier_baseline.economics.cost_per_correctly_automated

      assert {:error, :inconsistent_economic_provenance} =
               DecisionBenchmark.compare(
                 ["A@0.5=#{a_path}", "B@0.5=#{mismatch_path}"],
                 rank_by: :cost
               )
    end

    @tag :tmp_dir
    test "rejects cost calibration when calibration split has zero positives or zero correctly automated invoices",
         %{tmp_dir: tmp_dir} do
      no_pos_path = Path.join(tmp_dir, "no_pos.jsonl")
      zero_tn_path = Path.join(tmp_dir, "zero_tn.jsonl")

      write_jsonl(no_pos_path, [
        econ_row("tr-1", "train", false, 0.10, "verified", 0.01, 1),
        econ_row("te-1", "test", false, 0.10, "verified", 0.01, 1)
      ])

      assert {:error, {:pin_threshold_required, "NoPos"}} =
               DecisionBenchmark.compare(
                 ["NoPos=#{no_pos_path}"],
                 thresholds: [0.30, 0.50, 0.80],
                 extraction_cost: 0.01,
                 calibrate_by: :cost,
                 max_escaped_error_rate: 0.0
               )

      # Only positives on train -> TN == 0 at every threshold -> $/Auto is nil everywhere
      write_jsonl(zero_tn_path, [
        econ_row("tr-1", "train", true, 0.90, "rejected", 0.01, 1),
        econ_row("te-1", "test", false, 0.10, "verified", 0.01, 1)
      ])

      assert {:error, {:no_valid_cost_threshold, "ZeroTN"}} =
               DecisionBenchmark.compare(
                 ["ZeroTN=#{zero_tn_path}"],
                 thresholds: [0.30, 0.50, 0.80],
                 extraction_cost: 0.01,
                 calibrate_by: :cost,
                 max_escaped_error_rate: 0.0
               )
    end
  end

  defp econ_row(doc_id, split, has_error?, prob, verifier_status, call_cost, attempts) do
    records = List.duplicate(%{"cost" => call_cost, "usage" => nil}, attempts)

    eval_row(doc_id, split, has_error?, prob, verifier_status, 20, {100, 10, call_cost})
    |> Map.put("page_count", 2)
    |> put_in(["baseline_jev", "attempts"], attempts)
    |> put_in(["baseline_jev", "attempt_records"], records)
  end

  defp failed_econ_row(doc_id, split, has_error?, call_cost, attempts) do
    records = List.duplicate(%{"cost" => call_cost, "usage" => nil}, attempts)

    eval_row(doc_id, split, has_error?, 0.1, "verified", 20, {100, 10, nil})
    |> Map.put("page_count", 2)
    |> Map.put("baseline_jev", %{
      "status" => "verification_failed",
      "error" => "timeout",
      "attempts" => attempts,
      "attempt_records" => records
    })
  end

  defp eval_row(
         doc_id,
         split,
         has_error?,
         prob,
         verifier_status,
         latency_ms,
         {in_tok, out_tok, cost}
       ) do
    usage =
      %{"input_tokens" => in_tok, "output_tokens" => out_tok}
      |> then(fn u -> if cost, do: Map.put(u, "total_cost", cost), else: u end)

    %{
      "document_id" => doc_id,
      "split" => split,
      "ocr_faithful" => true,
      "ocr_markdown" => "Receipt #{doc_id}",
      "currency_hint" => "CHF",
      "candidate_extraction" => %{
        "amount_to_pay_cents" => 1200,
        "currency" => "CHF",
        "invoice_date" => "2026-04-01",
        "invoice_number" => "INV-1",
        "issuer" => "Coop",
        "reason_for_payment" => "Food"
      },
      "expected_verdict" => if(has_error?, do: "needs_review", else: "verified"),
      "expected_field_issues" => if(has_error?, do: ["amount_to_pay_cents"], else: []),
      "baseline_verifier" => %{"status" => verifier_status, "field_issues" => []},
      "baseline_jev" => %{
        "status" => if(prob >= 0.5, do: "needs_review", else: "verified"),
        "model" => "m1",
        "prompt_version" => "v2",
        "review_threshold" => 0.5,
        "max_error_probability" => prob,
        "field_probabilities" => %{"amount_to_pay_cents" => prob},
        "field_issues" => if(prob >= 0.5, do: ["amount_to_pay_cents"], else: []),
        "error" => nil,
        "usage" => usage,
        "provider" => "google",
        "input_mode" => "ocr",
        "latency_ms" => latency_ms
      }
    }
  end

  defp write_jsonl(path, rows) do
    File.write!(path, Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n")
  end
end
