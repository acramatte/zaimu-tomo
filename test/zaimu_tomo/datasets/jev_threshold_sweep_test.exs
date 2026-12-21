defmodule ZaimuTomo.Datasets.JevThresholdSweepTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.ZaimuTomo.Dataset.SweepJev
  alias ZaimuTomo.Datasets.DecisionBenchmark
  alias ZaimuTomo.Datasets.JevThresholdSweep
  alias ZaimuTomo.DecisionSpec
  alias ZaimuTomo.Storage

  @tag :tmp_dir
  test "sweeps canonical.jsonl, compares against LLM verifier, computes per-field stats, and writes JSON without PII",
       %{tmp_dir: tmp_dir} do
    canonical_path = Path.join(tmp_dir, "canonical.jsonl")
    json_path = Path.join(tmp_dir, "sweep.json")

    records = [
      # Doc 1 (train): Mistral-like currency error — Jev 0.73, Verifier rejected
      canonical_record(1, "train",
        review_status: "amended",
        human_thumbs: false,
        ground_truth:
          invoice(4, "USD", "2026-12-01", "MSTRL-1", "Secret Vendor Alpha", "API fees"),
        run_output: invoice(4, "CHF", "2026-12-01", "MSTRL-1", "Secret Vendor Alpha", "API fees"),
        verifier_status: "rejected",
        field_probabilities: %{
          "amount_to_pay_cents" => 0.21,
          "currency" => 0.73,
          "invoice_date" => 0.04,
          "invoice_number" => 0.02,
          "issuer" => 0.05,
          "reason_for_payment" => 0.09
        }
      ),
      # Doc 2 (validation): TCS-like invoice_number error — Jev 0.34, Verifier rejected
      canonical_record(2, "validation",
        review_status: "amended",
        human_thumbs: false,
        ground_truth: invoice(3200, "CHF", "2026-11-24", "50015729240", "TCS", "Membership"),
        run_output: invoice(3200, "CHF", "2026-11-24", "103.794.041", "TCS", "Membership"),
        verifier_status: "rejected",
        field_probabilities: %{
          "amount_to_pay_cents" => 0.04,
          "currency" => 0.03,
          "invoice_date" => 0.04,
          "invoice_number" => 0.34,
          "issuer" => 0.03,
          "reason_for_payment" => 0.09
        }
      ),
      # Doc 3 (test): Galaxus-like reason_for_payment error — Jev 0.32 (+ amount 0.51), Verifier rejected
      canonical_record(3, "test",
        review_status: "amended",
        human_thumbs: false,
        ground_truth: invoice(23_813, "CHF", "2026-10-28", "208896683", "Galaxus", "Babycook"),
        run_output:
          invoice(
            23_813,
            "CHF",
            "2026-10-28",
            "208896683",
            "Galaxus",
            "Invoice for products and services"
          ),
        verifier_status: "rejected",
        field_probabilities: %{
          "amount_to_pay_cents" => 0.51,
          "currency" => 0.03,
          "invoice_date" => 0.05,
          "invoice_number" => 0.05,
          "issuer" => 0.03,
          "reason_for_payment" => 0.32
        }
      ),
      # Doc 4 (train): clean approved invoice with harmless reason paraphrase (human_thumbs: true)
      canonical_record(4, "train",
        review_status: "approved",
        human_thumbs: true,
        ground_truth: invoice(8800, "CHF", "2026-10-06", "INV-4", "ZVV", "Travelcard"),
        run_output: invoice(8800, "CHF", "2026-10-06", "INV-4", "ZVV", "Transit pass"),
        verifier_status: "verified",
        field_probabilities: %{
          "amount_to_pay_cents" => 0.05,
          "currency" => 0.02,
          "invoice_date" => 0.04,
          "invoice_number" => 0.03,
          "issuer" => 0.03,
          "reason_for_payment" => 0.08
        }
      ),
      # Doc 5 (test): clean approved paid-receipt causing a 0.42 false alarm on amount
      canonical_record(5, "test",
        review_status: "approved",
        human_thumbs: true,
        ground_truth: invoice(5000, "CHF", "2026-10-10", "INV-5", "Coop", "Groceries"),
        run_output: invoice(5000, "CHF", "2026-10-10", "INV-5", "Coop", "Groceries"),
        verifier_status: "verified",
        field_probabilities: %{
          "amount_to_pay_cents" => 0.42,
          "currency" => 0.02,
          "invoice_date" => 0.03,
          "invoice_number" => 0.04,
          "issuer" => 0.02,
          "reason_for_payment" => 0.06
        }
      ),
      # Skipped: rejected review (no ground truth)
      canonical_record(6, "train",
        review_status: "rejected",
        ground_truth: nil,
        run_output: invoice(100, "CHF", "2026-10-01", "INV-6", "Test", "Fee"),
        field_probabilities: %{"amount_to_pay_cents" => 0.1}
      ),
      # Skipped: ocr_faithful: false
      canonical_record(7, "train",
        review_status: "approved",
        ocr_faithful: false,
        ground_truth: invoice(100, "CHF", "2026-10-01", "INV-7", "Test", "Fee"),
        run_output: invoice(100, "CHF", "2026-10-01", "INV-7", "Test", "Fee"),
        field_probabilities: %{"amount_to_pay_cents" => 0.1}
      ),
      # Skipped: missing Jev shadow
      canonical_record(8, "train",
        review_status: "approved",
        ground_truth: invoice(100, "CHF", "2026-10-01", "INV-8", "Test", "Fee"),
        run_output: invoice(100, "CHF", "2026-10-01", "INV-8", "Test", "Fee"),
        typesafe_shadow: nil
      ),
      # Skipped: failed Jev shadow
      canonical_record(9, "train",
        review_status: "approved",
        ground_truth: invoice(100, "CHF", "2026-10-01", "INV-9", "Test", "Fee"),
        run_output: invoice(100, "CHF", "2026-10-01", "INV-9", "Test", "Fee"),
        typesafe_shadow: %{"status" => "verification_failed", "error" => "timeout"}
      ),
      # Skipped: shadow missing field_probabilities
      canonical_record(10, "train",
        review_status: "approved",
        ground_truth: invoice(100, "CHF", "2026-10-01", "INV-10", "Test", "Fee"),
        run_output: invoice(100, "CHF", "2026-10-01", "INV-10", "Test", "Fee"),
        typesafe_shadow: %{"status" => "verified", "max_error_probability" => 0.1}
      )
    ]

    write_jsonl(canonical_path, records)

    assert {:ok, report} =
             JevThresholdSweep.sweep(
               input: canonical_path,
               thresholds: [0.20, 0.30, 0.50, 0.70],
               output_json: json_path
             )

    assert report.total_records == 10
    assert report.evaluated_count == 5
    assert report.positive_count == 3
    assert report.negative_count == 2
    assert report.models == ["jev-1.14.0"]
    assert report.recorded_thresholds == [0.7]

    assert report.skipped == %{
             split_filtered: 0,
             prompt_version_filtered: 0,
             no_ground_truth: 1,
             ocr_unfaithful: 1,
             no_jev_shadow: 1,
             jev_failed: 1,
             no_field_probabilities: 1
           }

    by_t = Map.new(report.thresholds, &{&1.threshold, &1})

    # At 0.70: only Doc 1 (0.73) is flagged; Docs 2 & 3 are missed (FN=2)
    assert by_t[0.70].tp == 1
    assert by_t[0.70].fn_count == 2
    assert by_t[0.70].fp == 0
    assert by_t[0.70].tn == 2
    assert_in_delta by_t[0.70].recall, 1 / 3, 1.0e-6
    assert_in_delta by_t[0.70].verifier_agreement, 3 / 5, 1.0e-6

    # At 0.30: all 3 errors caught (TP=3, FN=0), Doc 5 flagged (FP=1, TN=1)
    assert by_t[0.30].tp == 3
    assert by_t[0.30].fn_count == 0
    assert by_t[0.30].fp == 1
    assert by_t[0.30].tn == 1
    assert_in_delta by_t[0.30].recall, 1.0, 1.0e-6
    assert_in_delta by_t[0.30].precision, 0.75, 1.0e-6
    assert_in_delta by_t[0.30].fpr, 0.5, 1.0e-6
    assert_in_delta by_t[0.30].verifier_agreement, 4 / 5, 1.0e-6

    # Best F2 picks 0.30 (higher threshold than 0.20 with identical TP/FP)
    assert report.recommended_threshold == 0.30
    assert report.focus_threshold == 0.30

    # Baseline LLM verifier caught all 3 with 0 false positives
    assert report.verifier_baseline.evaluated_count == 5
    assert report.verifier_baseline.tp == 3
    assert report.verifier_baseline.fn_count == 0
    assert report.verifier_baseline.fp == 0
    assert report.verifier_baseline.tn == 2

    # Per-field breakdown flags amount_to_pay_cents clean_max=0.51 and invoice_number err_min=0.34
    per_field = Map.new(report.per_field, &{&1.field, &1})
    assert per_field["amount_to_pay_cents"].error_count == 0
    assert per_field["amount_to_pay_cents"].clean_max == 0.51
    assert per_field["invoice_number"].error_count == 1
    assert per_field["invoice_number"].error_min == 0.34
    assert per_field["reason_for_payment"].error_count == 1
    assert per_field["reason_for_payment"].error_min == 0.32
    assert per_field["currency"].error_count == 1
    assert per_field["currency"].error_min == 0.73

    assert report.missed_errors == []
    assert [%{document_id: 5, flagged_fields: ["amount_to_pay_cents"]}] = report.false_positives

    # Formatted text & JSON report contain no PII (vendor names / OCR text)
    formatted = JevThresholdSweep.format_report(report)
    assert formatted =~ "Jev Threshold Calibration Sweep"
    assert formatted =~ "LLM Ver"
    assert formatted =~ "Recommended threshold (best F2): 0.30"
    refute formatted =~ "Secret Vendor Alpha"
    refute formatted =~ "OCR markdown"

    json_body = File.read!(json_path)
    decoded = Jason.decode!(json_body)
    assert decoded["recommended_threshold"] == 0.30
    assert decoded["evaluated_count"] == 5
    refute json_body =~ "Secret Vendor Alpha"
  end

  @tag :tmp_dir
  test "reads exported eval/*.jsonl rows, filters splits, and tracks unscored optional-field errors",
       %{
         tmp_dir: tmp_dir
       } do
    eval_path = Path.join(tmp_dir, "representative.jsonl")

    rows = [
      # Test split: omitted optional reason_for_payment was actually an error (unscored by Jev)
      %{
        "document_id" => 101,
        "split" => "test",
        "ocr_faithful" => true,
        "expected_verdict" => "rejected",
        "expected_field_issues" => ["reason_for_payment"],
        "baseline_verifier" => %{"status" => "rejected", "field_issues" => ["reason_for_payment"]},
        "baseline_jev" => %{
          "status" => "verified",
          "model" => "jev-1.14.0",
          "review_threshold" => 0.7,
          "max_error_probability" => 0.12,
          "field_probabilities" => %{
            "amount_to_pay_cents" => 0.12,
            "currency" => 0.02,
            "invoice_date" => 0.03,
            "invoice_number" => 0.04,
            "issuer" => 0.05
          }
        }
      },
      # Test split: clean invoice
      %{
        "document_id" => 102,
        "split" => "test",
        "ocr_faithful" => true,
        "expected_verdict" => "verified",
        "expected_field_issues" => [],
        "baseline_verifier" => %{"status" => "verified", "field_issues" => []},
        "baseline_jev" => %{
          "status" => "verified",
          "model" => "jev-1.14.0",
          "review_threshold" => 0.7,
          "max_error_probability" => 0.08,
          "field_probabilities" => %{
            "amount_to_pay_cents" => 0.08,
            "currency" => 0.02,
            "invoice_date" => 0.03,
            "issuer" => 0.04
          }
        }
      },
      # Validation split: filtered out when splits: "test"
      %{
        "document_id" => 103,
        "split" => "validation",
        "ocr_faithful" => true,
        "expected_verdict" => "verified",
        "expected_field_issues" => [],
        "baseline_verifier" => %{"status" => "verified"},
        "baseline_jev" => %{
          "status" => "verified",
          "field_probabilities" => %{"amount_to_pay_cents" => 0.05}
        }
      },
      # Test split: ocr_faithful: false -> skipped
      %{
        "document_id" => 104,
        "split" => "test",
        "ocr_faithful" => false,
        "expected_verdict" => nil,
        "expected_field_issues" => nil,
        "baseline_jev" => %{
          "status" => "verified",
          "field_probabilities" => %{"amount_to_pay_cents" => 0.05}
        }
      }
    ]

    write_jsonl(eval_path, rows)

    assert {:ok, report} =
             JevThresholdSweep.sweep(
               input: eval_path,
               splits: "test",
               thresholds: "0.10,0.30",
               focus_threshold: "0.25"
             )

    assert report.splits_filter == ["test"]
    assert report.evaluated_count == 2
    assert report.skipped.split_filtered == 1
    assert report.skipped.ocr_unfaithful == 1

    # focus_threshold 0.25 is injected into the sorted threshold list
    assert Enum.map(report.thresholds, & &1.threshold) == [0.10, 0.25, 0.30]
    assert report.focus_threshold == 0.25

    reason_stats = Enum.find(report.per_field, &(&1.field == "reason_for_payment"))
    assert reason_stats.error_count == 1
    assert reason_stats.unscored_errors == 1
    assert reason_stats.fn_count == 1
    assert reason_stats.error_min == nil
    assert [%{document_id: 101}] = report.missed_errors
  end

  test "reads canonical and eval JSONL objects from S3 via --from-s3 and --s3-key" do
    key = "datasets/v099/canonical.jsonl"

    record =
      canonical_record(201, "train",
        review_status: "approved",
        ground_truth: invoice(1000, "CHF", "2026-10-01", "INV-201", "Migros", "Groceries"),
        run_output: invoice(1000, "CHF", "2026-10-01", "INV-201", "Migros", "Groceries"),
        field_probabilities: %{"amount_to_pay_cents" => 0.04, "currency" => 0.02}
      )

    assert {:ok, ^key} = Storage.put_object(key, Jason.encode!(record) <> "\n")

    assert {:ok, report} = JevThresholdSweep.sweep(from_s3: true, version: "v099")
    assert report.source == "s3://#{key}"
    assert report.evaluated_count == 1
    assert report.positive_count == 0
    assert report.recommended_threshold == nil
    assert JevThresholdSweep.format_report(report) =~ "no ground-truth error cases"

    assert {:ok, report_by_key} = JevThresholdSweep.sweep(s3_key: key)
    assert report_by_key.evaluated_count == 1
  end

  test "handles empty eligible datasets and validates options cleanly" do
    assert {:ok, empty_report} = JevThresholdSweep.evaluate_records([])
    assert empty_report.evaluated_count == 0
    assert empty_report.recommended_threshold == nil
    assert JevThresholdSweep.format_report(empty_report) =~ "No eligible records"

    assert {:error, :missing_input} = JevThresholdSweep.sweep([])
    assert {:error, :missing_version} = JevThresholdSweep.sweep(from_s3: true)

    assert {:error, {:invalid_version, ".."}} =
             JevThresholdSweep.sweep(from_s3: true, version: "..")

    assert {:error, {:invalid_splits, ["bogus"]}} =
             JevThresholdSweep.evaluate_records([], splits: "bogus")

    assert {:error, {:invalid_thresholds, "1.5"}} =
             JevThresholdSweep.evaluate_records([], thresholds: "1.5")

    assert {:error, {:invalid_focus_threshold, "nope"}} =
             JevThresholdSweep.evaluate_records([], focus_threshold: "nope")
  end

  @tag :tmp_dir
  test "mix zaimu_tomo.dataset.sweep_jev runs offline on a local JSONL file and rejects invalid CLI args",
       %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "canonical.jsonl")

    record =
      canonical_record(301, "validation",
        review_status: "amended",
        human_thumbs: false,
        ground_truth: invoice(500, "USD", "2026-11-01", "INV-301", "Mistral", "API"),
        run_output: invoice(500, "CHF", "2026-11-01", "INV-301", "Mistral", "API"),
        field_probabilities: %{"currency" => 0.73, "amount_to_pay_cents" => 0.10}
      )

    write_jsonl(path, [record])

    output =
      capture_io(fn ->
        SweepJev.run([
          "--input",
          path,
          "--splits",
          "validation",
          "--thresholds",
          "0.3,0.7"
        ])
      end)

    assert output =~ "Jev Threshold Calibration Sweep"
    assert output =~ "evaluated: 1 / 1 (1 with errors, 0 clean)"
    assert output =~ "0.70"

    assert_raise Mix.Error, ~r/usage: mix zaimu_tomo\.dataset\.sweep_jev/, fn ->
      SweepJev.run([])
    end
  end

  @tag :tmp_dir
  test "replays eligible records (including older rows without shadows), saves replayed JSONL, and tracks failures",
       %{tmp_dir: tmp_dir} do
    input_path = Path.join(tmp_dir, "canonical.jsonl")
    saved_path = Path.join(tmp_dir, "replayed.jsonl")

    records = [
      # Doc 401: previously had NO Jev shadow, real currency error
      canonical_record(401, "train",
        review_status: "amended",
        human_thumbs: false,
        ground_truth: invoice(4, "USD", "2026-12-01", "INV-401", "Mistral", "OCR API"),
        run_output: invoice(4, "CHF", "2026-12-01", "INV-401", "Mistral", "OCR API"),
        typesafe_shadow: nil
      ),
      # Doc 402: previously had noisy 0.65 currency FP, clean after replay
      canonical_record(402, "train",
        review_status: "approved",
        ground_truth: invoice(3200, "CHF", "2026-11-24", "INV-402", "TCS", "Membership"),
        run_output: invoice(3200, "CHF", "2026-11-24", "INV-402", "TCS", "Membership"),
        field_probabilities: %{"currency" => 0.65, "amount_to_pay_cents" => 0.10}
      ),
      # Doc 403: replay returns transient timeout -> recorded as jev_failed
      canonical_record(403, "validation",
        review_status: "approved",
        ground_truth: invoice(1000, "CHF", "2026-11-01", "INV-403", "Coop", "Groceries"),
        run_output: invoice(1000, "CHF", "2026-11-01", "INV-403", "Coop", "Groceries"),
        typesafe_shadow: nil
      ),
      # Doc 404: filtered out by split -> never replayed
      canonical_record(404, "test",
        review_status: "approved",
        ground_truth: invoice(500, "CHF", "2026-11-02", "INV-404", "SBB", "Ticket"),
        run_output: invoice(500, "CHF", "2026-11-02", "INV-404", "SBB", "Ticket"),
        typesafe_shadow: nil
      )
    ]

    write_jsonl(input_path, records)

    replay_fun = fn markdown, candidate, _hint ->
      cond do
        markdown =~ "401" ->
          {:ok,
           %{
             "status" => "needs_review",
             "model" => "jev-1.14.0",
             "review_threshold" => 0.7,
             "max_error_probability" => 0.92,
             "field_issues" => "currency",
             "field_probabilities" => %{
               "amount_to_pay_cents" => 0.04,
               "currency" => 0.92,
               "invoice_date" => 0.02,
               "invoice_number" => 0.02,
               "issuer" => 0.02,
               "reason_for_payment" => 0.03
             },
             "usage" => %{input_tokens: 100, output_tokens: 6}
           }}

        markdown =~ "402" and candidate["currency"] == "CHF" ->
          {:ok,
           %{
             "status" => "verified",
             "model" => "jev-1.14.0",
             "review_threshold" => 0.7,
             "max_error_probability" => 0.08,
             "field_probabilities" => %{
               "amount_to_pay_cents" => 0.04,
               "currency" => 0.08,
               "invoice_date" => 0.02,
               "invoice_number" => 0.02,
               "issuer" => 0.02,
               "reason_for_payment" => 0.03
             }
           }}

        markdown =~ "403" ->
          {:error, :timeout}
      end
    end

    assert {:ok, report} =
             JevThresholdSweep.sweep(
               input: input_path,
               splits: "train,validation",
               thresholds: [0.30, 0.70],
               replay: true,
               concurrency: 2,
               save_replay: saved_path,
               replay_fun: replay_fun
             )

    assert report.replay == %{
             attempted: 3,
             succeeded: 2,
             failed: 1,
             error_counts: %{"timeout" => 1},
             saved_path: saved_path
           }

    assert report.evaluated_count == 2
    assert report.positive_count == 1
    assert report.negative_count == 1
    assert report.skipped.jev_failed == 1
    assert report.skipped.split_filtered == 1
    assert report.recommended_threshold == 0.70

    formatted = JevThresholdSweep.format_report(report)
    assert formatted =~ "replay: 3 records evaluated live (2 ok, 1 failed: timeout=1)"
    assert formatted =~ saved_path

    # Re-running offline on the saved replay JSONL produces identical metrics without calling Jev
    assert {:ok, offline_report} =
             JevThresholdSweep.sweep(
               input: saved_path,
               splits: "train,validation",
               thresholds: [0.30, 0.70]
             )

    assert offline_report.replay == nil
    assert offline_report.evaluated_count == 2
    assert offline_report.recommended_threshold == 0.70
    assert offline_report.skipped.jev_failed == 1
  end

  test "returns clear errors when replay is requested without TypeSafe config or invalid concurrency" do
    original = Application.fetch_env!(:zaimu_tomo, :typesafe)
    Application.put_env(:zaimu_tomo, :typesafe, enabled: false)
    on_exit(fn -> Application.put_env(:zaimu_tomo, :typesafe, original) end)

    assert {:error, :typesafe_not_configured} =
             JevThresholdSweep.evaluate_records([], replay: true)

    assert {:error, {:invalid_concurrency, 0}} =
             JevThresholdSweep.evaluate_records([], concurrency: 0)

    assert {:error, {:invalid_concurrency, 99}} =
             JevThresholdSweep.evaluate_records([], concurrency: 99)

    assert {:error, {:invalid_prompt_version, [".."]}} =
             JevThresholdSweep.evaluate_records([], prompt_version: "..")
  end

  @tag :tmp_dir
  test "filters by --prompt-version, warns when versions are mixed, and preserves prompt_version on replay",
       %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "mixed.jsonl")
    saved_path = Path.join(tmp_dir, "replayed.jsonl")

    records = [
      # Legacy pre-versioned shadow (prompt_version: nil -> "unversioned")
      canonical_record(501, "train",
        review_status: "approved",
        ground_truth: invoice(1000, "CHF", "2026-10-01", "INV-501", "Coop", "Groceries"),
        run_output: invoice(1000, "CHF", "2026-10-01", "INV-501", "Coop", "Groceries"),
        field_probabilities: %{"currency" => 0.65, "amount_to_pay_cents" => 0.10}
      ),
      # Current v2 shadow with real error
      canonical_record(502, "train",
        review_status: "amended",
        human_thumbs: false,
        prompt_version: "v2",
        ground_truth: invoice(500, "USD", "2026-12-01", "INV-502", "Mistral", "OCR API"),
        run_output: invoice(500, "CHF", "2026-12-01", "INV-502", "Mistral", "OCR API"),
        field_probabilities: %{"currency" => 0.90, "amount_to_pay_cents" => 0.04}
      )
    ]

    write_jsonl(path, records)

    # Unfiltered sweep shows both versions and prints a mixed-version note
    assert {:ok, mixed_report} = JevThresholdSweep.sweep(input: path, thresholds: [0.50])
    assert mixed_report.evaluated_count == 2
    assert mixed_report.prompt_versions == ["unversioned", "v2"]
    assert mixed_report.prompt_version_filter == :all

    mixed_output = JevThresholdSweep.format_report(mixed_report)
    assert mixed_output =~ "prompt version(s): unversioned, v2"
    assert mixed_output =~ "mixed Jev prompt versions (unversioned, v2)"

    # Filtering to v2 excludes unversioned legacy shadows
    assert {:ok, v2_report} =
             JevThresholdSweep.sweep(input: path, prompt_version: "v2", thresholds: [0.50])

    assert v2_report.evaluated_count == 1
    assert v2_report.prompt_versions == ["v2"]
    assert v2_report.prompt_version_filter == ["v2"]
    assert v2_report.skipped.prompt_version_filtered == 1
    refute JevThresholdSweep.format_report(v2_report) =~ "mixed Jev prompt versions"

    # Filtering to unversioned isolates legacy shadows via CLI
    cli_output =
      capture_io(fn ->
        SweepJev.run([
          "--input",
          path,
          "--prompt-version",
          "unversioned",
          "--thresholds",
          "0.5"
        ])
      end)

    assert cli_output =~ "prompt version filter: unversioned"
    assert cli_output =~ "prompt_version_filtered=1"

    # Replay preserves prompt_version into saved JSONL
    replay_fun = fn _md, _cand, _hint ->
      {:ok,
       %{
         "status" => "verified",
         "model" => "jev-1.14.0",
         "prompt_version" => "v2",
         "review_threshold" => 0.5,
         "max_error_probability" => 0.05,
         "field_probabilities" => %{"currency" => 0.05}
       }}
    end

    assert {:ok, replayed} =
             JevThresholdSweep.sweep(
               input: path,
               replay: true,
               save_replay: saved_path,
               prompt_version: "v2",
               replay_fun: replay_fun
             )

    assert replayed.evaluated_count == 2
    assert replayed.prompt_versions == ["v2"]

    assert {:ok, from_saved} =
             JevThresholdSweep.sweep(input: saved_path, prompt_version: "v2")

    assert from_saved.evaluated_count == 2
    assert from_saved.prompt_versions == ["v2"]
  end

  @tag :tmp_dir
  test "rejects malformed, reserved-in-list, wrong-case, and unmatched --prompt-version filters",
       %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "mixed.jsonl")

    records = [
      canonical_record(601, "train",
        review_status: "approved",
        ground_truth: invoice(1000, "CHF", "2026-10-01", "INV-601", "Coop", "Groceries"),
        run_output: invoice(1000, "CHF", "2026-10-01", "INV-601", "Coop", "Groceries"),
        field_probabilities: %{"currency" => 0.15}
      ),
      canonical_record(602, "train",
        review_status: "approved",
        prompt_version: "v2",
        ground_truth: invoice(2000, "CHF", "2026-10-02", "INV-602", "Migros", "Groceries"),
        run_output: invoice(2000, "CHF", "2026-10-02", "INV-602", "Migros", "Groceries"),
        field_probabilities: %{"currency" => 0.10}
      )
    ]

    write_jsonl(path, records)

    # All invalid/ambiguous filter strings fail with :invalid_prompt_version
    for bad <- ["all,", "v2,all", "ALL", "V2", "Unversioned", " all", "all ", "", "v2,"] do
      assert {:error, {:invalid_prompt_version, _}} =
               JevThresholdSweep.evaluate_records(records, prompt_version: bad),
             "expected #{inspect(bad)} to be rejected"
    end

    # Syntactically valid version tag matching 0 records fails loudly with available versions
    assert {:error, {:prompt_version_not_found, ["v3"], ["unversioned", "v2"]}} =
             JevThresholdSweep.evaluate_records(records, prompt_version: "v3")

    assert_raise Mix.Error,
                 ~r/no eligible records matched --prompt-version v3.*unversioned, v2/,
                 fn ->
                   SweepJev.run(["--input", path, "--prompt-version", "v3"])
                 end

    # Clean-only (0 ground-truth errors) mixed-version slice still emits the mixed-version warning
    assert {:ok, clean_mixed} = JevThresholdSweep.evaluate_records(records, thresholds: [0.50])
    assert clean_mixed.positive_count == 0
    assert clean_mixed.prompt_versions == ["unversioned", "v2"]

    formatted = JevThresholdSweep.format_report(clean_mixed)
    assert formatted =~ "no ground-truth error cases"
    assert formatted =~ "mixed Jev prompt versions (unversioned, v2)"

    # Live replay with an incompatible --prompt-version fails fast before calling TypeSafe
    original = Application.fetch_env!(:zaimu_tomo, :typesafe)
    test_pid = self()

    Application.put_env(:zaimu_tomo, :typesafe,
      enabled: true,
      api_key: "test-key",
      evaluator: fn _model, _state, _questions, _opts ->
        send(test_pid, :typesafe_called)
        {:error, :unexpected}
      end
    )

    on_exit(fn -> Application.put_env(:zaimu_tomo, :typesafe, original) end)

    assert {:error, {:incompatible_replay_prompt_version, ["unversioned"], "v2"}} =
             JevThresholdSweep.evaluate_records(records,
               replay: true,
               prompt_version: "unversioned"
             )

    refute_received :typesafe_called
  end

  @tag :tmp_dir
  test "replays canonical records against Cloudflare Clef 2 when provider is cloudflare and validates config",
       %{tmp_dir: tmp_dir} do
    original = Application.get_env(:zaimu_tomo, :cloudflare)
    stub = __MODULE__.ClefStub

    on_exit(fn ->
      if original do
        Application.put_env(:zaimu_tomo, :cloudflare, original)
      else
        Application.delete_env(:zaimu_tomo, :cloudflare)
      end
    end)

    canonical_path = Path.join(tmp_dir, "canonical.jsonl")
    saved_path = Path.join(tmp_dir, "clef2-replayed.jsonl")

    records = [
      canonical_record(1, "train",
        review_status: "amended",
        human_thumbs: false,
        ground_truth: invoice(1000, "USD", "2026-12-01", "INV-1", "Vendor A", "Hosting"),
        run_output: invoice(1000, "CHF", "2026-12-01", "INV-1", "Vendor A", "Hosting"),
        typesafe_shadow: nil
      ),
      canonical_record(2, "train",
        review_status: "approved",
        ground_truth: invoice(2500, "CHF", "2026-12-02", "INV-2", "Vendor B", "Supplies"),
        run_output: invoice(2500, "CHF", "2026-12-02", "INV-2", "Vendor B", "Supplies"),
        typesafe_shadow: nil
      )
    ]

    write_jsonl(canonical_path, records)

    # Missing credentials fail fast before issuing requests
    Application.put_env(:zaimu_tomo, :cloudflare, [])

    assert {:error, {:cloudflare_not_configured, :missing_account_id}} =
             JevThresholdSweep.sweep(input: canonical_path, replay: true, provider: "cloudflare")

    assert {:error, {:invalid_provider, "bogus"}} =
             JevThresholdSweep.sweep(input: canonical_path, replay: true, provider: "bogus")

    # Configured Cloudflare Clef-2 replays cleanly and saves offline JSONL
    Application.put_env(:zaimu_tomo, :cloudflare,
      base_url: "https://api.cloudflare.test/client/v4",
      account_id: "acct-sweep",
      api_token: "cf-sweep-token",
      max_retries: 0,
      req_options: [plug: {Req.Test, stub}]
    )

    Req.Test.set_req_test_to_shared(%{})

    Req.Test.expect(stub, 2, fn conn ->
      assert conn.request_path == "/client/v4/accounts/acct-sweep/ai/run/@cf/cloudflare/clef-2"
      req = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert req["model"] == "clef-2"

      probs =
        if String.contains?(req["state"]["ocr_markdown"], "for 1") do
          %{
            "amount_supported" => 0.98,
            "invoice_date_supported" => 0.99,
            "currency_supported" => 0.08,
            "reason_for_payment_supported" => 0.97,
            "issuer_supported" => 0.99,
            "invoice_number_supported" => 0.98
          }
        else
          %{
            "amount_supported" => 0.99,
            "invoice_date_supported" => 0.99,
            "currency_supported" => 0.99,
            "reason_for_payment_supported" => 0.98,
            "issuer_supported" => 0.99,
            "invoice_number_supported" => 0.99
          }
        end

      answers = Map.new(probs, fn {id, p} -> {id, %{"type" => "noul", "noul" => p}} end)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{
          "success" => true,
          "result" => %{
            "model" => "clef-2",
            "answers" => answers,
            "usage" => %{"input_tokens" => 350, "output_tokens" => 0}
          },
          "errors" => [],
          "messages" => []
        })
      )
    end)

    assert {:ok, report} =
             JevThresholdSweep.sweep(
               input: canonical_path,
               replay: true,
               provider: "cloudflare",
               model: "clef-2",
               concurrency: 2,
               save_replay: saved_path
             )

    assert report.evaluated_count == 2
    assert report.models == ["clef-2"]
    assert report.replay.succeeded == 2
    assert report.replay.failed == 0
    assert File.exists?(saved_path)

    row_50 = Enum.find(report.thresholds, &(&1.threshold == 0.5))
    assert row_50.tp == 1
    assert row_50.fn_count == 0
    assert row_50.fp == 0
    assert row_50.tn == 1
  end

  @tag :tmp_dir
  test "all three OCR models share the canonical cohort and retain failed request counts", %{
    tmp_dir: dir
  } do
    truth = invoice(900, "CHF", "2026-04-01", "INV-1", "Store", "Food")

    rows =
      for id <- 1..3 do
        canonical_record(id, if(id == 1, do: "train", else: "test"),
          ground_truth: truth,
          run_output: %{truth | "currency" => "EUR"},
          typesafe_shadow: nil
        )
      end

    path = Path.join(dir, "canonical.jsonl")
    write_jsonl(path, rows)

    replay = fn
      %{provider: :google}, "OCR markdown for 3", _, _ ->
        {:error, :timeout}

      spec, _, _, _ ->
        {:ok,
         shadow(spec.model, 0.8,
           prompt_version: "v2",
           provider: to_string(spec.provider),
           input_mode: "ocr"
         )}
    end

    specs = ~w(typesafe:jev-1.14.0 cloudflare:clef-2 google:gemini-decision-2)

    assert {:ok, report} =
             DecisionBenchmark.run_specs(specs, input: path, replay_fun: replay, save_dir: dir)

    assert length(report.entries) == 3
    assert Enum.all?(report.entries, &(&1.test.tp == 1 and &1.test.evaluated_count == 1))
    assert Enum.find(report.entries, &(&1.providers == ["google"])).operational.failures == 1

    assert {:ok, offline} =
             DecisionBenchmark.compare(Enum.map(report.entries, &Map.take(&1, [:label, :path])))

    assert report.entries == offline.entries
  end

  describe "direct PDF replay and document skips" do
    @tag :tmp_dir
    test "clears pre-existing stale shadows on skipped non-PDF rows and keeps exact skipped/replay keys",
         %{tmp_dir: tmp_dir} do
      pdf_bytes = "%PDF-1.4\npdf-doc\n%%EOF"
      docs_dir = Path.join(tmp_dir, "docs")
      save_path = Path.join(tmp_dir, "replayed_pdf.jsonl")
      File.mkdir_p!(Path.join(docs_dir, "documents"))
      File.write!(Path.join(docs_dir, "documents/doc-1.pdf"), pdf_bytes)

      stale = shadow("jev-old", 0.9, prompt_version: "v2")
      pdf_row = Map.put(pdf_row("doc-1"), "baseline_jev", stale)

      png_row = %{
        pdf_row
        | "document_id" => "doc-2",
          "s3_key" => "documents/doc-2.png",
          "mime_type" => "image/png",
          "expected_verdict" => "needs_review",
          "expected_field_issues" => ["amount_to_pay_cents"]
      }

      replay_fun = fn doc_payload, _candidate, _currency_hint ->
        assert doc_payload.bytes == pdf_bytes
        assert doc_payload.mime_type == "application/pdf"

        {:ok, pdf_shadow()}
      end

      assert {:ok, report} =
               JevThresholdSweep.evaluate_records([pdf_row, png_row],
                 replay: true,
                 input_mode: :pdf,
                 documents_dir: docs_dir,
                 save_replay: save_path,
                 replay_fun: replay_fun
               )

      assert report.evaluated_count == 1
      assert report.prompt_versions == ["v2-doc"]
      assert report.skipped.no_jev_shadow == 1
      assert Map.keys(report.skipped) |> length() == 7

      assert report.replay.attempted == 1
      assert report.replay.succeeded == 1
      assert report.replay.failed == 0
      assert report.replay.document_skips == %{non_pdf_document: 1}
      assert JevThresholdSweep.format_report(report) =~ "doc skips: non_pdf_document=1"

      json_map = JevThresholdSweep.to_json_map(report)
      assert json_map["replay"]["document_skips"] == %{"non_pdf_document" => 1}

      saved_rows =
        save_path
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      saved_pdf = Enum.find(saved_rows, &(&1["document_id"] == "doc-1"))
      saved_png = Enum.find(saved_rows, &(&1["document_id"] == "doc-2"))

      assert saved_pdf["baseline_jev"]["provider"] == "google"
      assert saved_pdf["baseline_jev"]["input_mode"] == "pdf"
      assert saved_pdf["baseline_jev"]["latency_ms"] == 35
      assert saved_png["baseline_jev"] == nil
    end

    @tag :tmp_dir
    test "include_ocr_unfaithful evaluates unfaithful OCR rows in PDF replay while default skips them",
         %{tmp_dir: tmp_dir} do
      pdf_bytes = "%PDF-1.4\nunfaithful\n%%EOF"
      docs_dir = Path.join(tmp_dir, "docs")
      File.mkdir_p!(docs_dir)
      File.write!(Path.join(docs_dir, "doc-u.pdf"), pdf_bytes)

      unfaithful_row = %{
        pdf_row("doc-u")
        | "ocr_faithful" => false,
          "ocr_markdown" => "garbled OCR"
      }

      replay_fun = fn _, _, _ -> {:ok, pdf_shadow()} end

      assert {:ok, default_report} =
               JevThresholdSweep.evaluate_records([unfaithful_row],
                 replay: true,
                 input_mode: :pdf,
                 documents_dir: docs_dir,
                 replay_fun: replay_fun
               )

      assert default_report.evaluated_count == 0
      assert default_report.skipped.ocr_unfaithful == 1
      refute Map.has_key?(default_report.replay, :document_skips)
      assert Map.keys(default_report.replay) |> length() == 5

      assert {:ok, included_report} =
               JevThresholdSweep.evaluate_records([unfaithful_row],
                 replay: true,
                 input_mode: :pdf,
                 documents_dir: docs_dir,
                 include_ocr_unfaithful: true,
                 replay_fun: replay_fun
               )

      assert included_report.evaluated_count == 1
      assert included_report.skipped.ocr_unfaithful == 0
    end
  end

  defp pdf_row(id) do
    %{
      "document_id" => id,
      "split" => "test",
      "s3_key" => "documents/#{id}.pdf",
      "mime_type" => "application/pdf",
      "ocr_faithful" => true,
      "ocr_markdown" => "Total CHF 12.00",
      "currency_hint" => "CHF",
      "candidate_extraction" => invoice(1200, "CHF", "2026-04-01", "INV-1", "Shop", "Food"),
      "expected_verdict" => "verified",
      "expected_field_issues" => []
    }
  end

  defp pdf_shadow do
    shadow("gemini-decision-2", 0.05,
      prompt_version: "v2-doc",
      provider: "google",
      input_mode: "pdf",
      latency_ms: 35
    )
  end

  defp shadow(model, prob, opts) do
    DecisionSpec.compose_shadow_result(
      model,
      %{"amount_to_pay_cents" => prob},
      0.5,
      %{input_tokens: 100},
      opts
    )
  end

  defp write_jsonl(path, rows) do
    File.write!(path, Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n")
  end

  @tag :tmp_dir
  test "computes automation economics per threshold (including verification_failed fallbacks) and supports cost calibration",
       %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "econ_canonical.jsonl")

    records = [
      # Doc 1: extraction error (caught at <= 0.70), 2 extraction runs (1 retry)
      canonical_record(1, "train",
        review_status: "amended",
        human_thumbs: false,
        ground_truth: invoice(1000, "USD", "2026-12-01", "INV-1", "Vendor A", "Fee"),
        run_output: invoice(1000, "CHF", "2026-12-01", "INV-1", "Vendor A", "Fee"),
        verifier_status: "rejected",
        field_probabilities: %{"currency" => 0.75}
      )
      |> Map.put("document", %{"page_count" => 2})
      |> update_in(["processing_runs"], fn [success] ->
        [
          %{"status" => "failed", "extraction" => %{"cost" => 0.004}},
          put_in(success, ["extraction", "cost"], 0.004)
          |> put_in(["verification", "cost"], 0.04)
          |> put_in(["verification", "attempts"], 2)
          |> put_in(["verification", "attempt_records"], [
            %{"cost" => 0.02, "usage" => nil},
            %{"cost" => 0.02, "usage" => nil}
          ])
        ]
      end),
      # Doc 2: clean invoice, moderate probability 0.40 (FP at 0.30, TN at 0.50)
      canonical_record(2, "train",
        review_status: "approved",
        human_thumbs: true,
        ground_truth: invoice(2000, "CHF", "2026-12-02", "INV-2", "Vendor B", "Food"),
        run_output: invoice(2000, "CHF", "2026-12-02", "INV-2", "Vendor B", "Food"),
        verifier_status: "verified",
        field_probabilities: %{"amount_to_pay_cents" => 0.40}
      )
      |> put_in(["processing_runs", Access.at(0), "extraction", "cost"], 0.004)
      |> put_in(["processing_runs", Access.at(0), "verification", "cost"], 0.02),
      # Doc 3: clean invoice, low probability 0.10 (TN at 0.30 and 0.50)
      canonical_record(3, "train",
        review_status: "approved",
        human_thumbs: true,
        ground_truth: invoice(3000, "CHF", "2026-12-03", "INV-3", "Vendor C", "Book"),
        run_output: invoice(3000, "CHF", "2026-12-03", "INV-3", "Vendor C", "Book"),
        verifier_status: "verified",
        field_probabilities: %{"amount_to_pay_cents" => 0.10}
      )
      |> put_in(["processing_runs", Access.at(0), "extraction", "cost"], 0.004)
      |> put_in(["processing_runs", Access.at(0), "verification", "cost"], 0.02),
      # Doc 4: clean invoice whose Jev shadow failed -> routes to human review in economics
      canonical_record(4, "train",
        review_status: "approved",
        human_thumbs: true,
        ground_truth: invoice(4000, "CHF", "2026-12-04", "INV-4", "Vendor D", "Tools"),
        run_output: invoice(4000, "CHF", "2026-12-04", "INV-4", "Vendor D", "Tools"),
        verifier_status: "verified",
        typesafe_shadow: %{"status" => "verification_failed", "error" => "timeout"}
      )
      |> put_in(["processing_runs", Access.at(0), "extraction", "cost"], 0.004)
      |> put_in(["processing_runs", Access.at(0), "verification", "cost"], 0.02)
    ]

    write_jsonl(path, records)

    assert {:ok, report} =
             JevThresholdSweep.sweep(
               input: path,
               thresholds: [0.30, 0.50, 0.80],
               human_review_cost: 1.0,
               ocr_cost_per_page: 0.001,
               verification_cost: 0.0005,
               calibrate_by: :cost,
               min_recall: 1.0
             )

    # 0.80 violates min_recall=1.0 (misses Doc 1); between 0.30 (TN=1) and 0.50 (TN=2),
    # 0.50 minimizes $/Auto.
    assert report.recommended_threshold == 0.50
    assert report.evaluated_count == 3
    assert report.skipped.jev_failed == 1

    # Focus economics includes the 3 evaluated + 1 verification_failed = 4 invoices.
    # At 0.50: TN=2, TP=1, FP=0, verif_failed=1 -> human_review_cost = $2.00
    assert report.focus_economics.invoice_count == 4
    assert report.focus_economics.correctly_automated_count == 2
    assert report.focus_economics.verification_failed_count == 1
    assert report.focus_economics.extraction_retries == 1
    assert_in_delta report.focus_economics.human_review_cost, 2.0, 1.0e-6

    # Baseline verifier evaluates the exact same 4-invoice population as model economics
    assert report.verifier_baseline.economics.invoice_count == 4
    assert report.verifier_baseline.economics.correctly_automated_count == 3
    assert report.verifier_baseline.economics.verification_retries == 1
    assert_in_delta report.verifier_baseline.economics.verification_retry_cost, 0.02, 1.0e-6

    formatted = JevThresholdSweep.format_report(report)
    assert formatted =~ "Automation economics"
    assert formatted =~ "Priced"
    assert formatted =~ "E:4/4 V:4/4"
    assert formatted =~ "Recommended threshold (min $/Auto): 0.50"

    json = JevThresholdSweep.to_json_map(report)
    assert json["cost_model"]["calibrate_by"] == "cost"
    assert json["focus_economics"]["correctly_automated_count"] == 2

    assert_raise Mix.Error, ~r/--calibrate-by cost requires/, fn ->
      SweepJev.run(["--input", path, "--calibrate-by", "cost"])
    end
  end

  test "filters failed observations by --prompt-version so stale version failures do not contaminate economics" do
    records = [
      canonical_record(701, "train",
        review_status: "approved",
        prompt_version: "v2",
        ground_truth: invoice(1000, "CHF", "2026-12-01", "INV-701", "Coop", "Food"),
        run_output: invoice(1000, "CHF", "2026-12-01", "INV-701", "Coop", "Food"),
        field_probabilities: %{"amount_to_pay_cents" => 0.05}
      ),
      canonical_record(702, "train",
        review_status: "approved",
        ground_truth: invoice(2000, "CHF", "2026-12-02", "INV-702", "Migros", "Food"),
        run_output: invoice(2000, "CHF", "2026-12-02", "INV-702", "Migros", "Food"),
        typesafe_shadow: %{
          "status" => "verification_failed",
          "prompt_version" => "v1",
          "error" => "timeout"
        }
      )
    ]

    assert {:ok, v2_report} =
             JevThresholdSweep.evaluate_records(records,
               prompt_version: "v2",
               thresholds: [0.50],
               verification_cost: 0.01
             )

    assert v2_report.evaluated_count == 1
    assert v2_report.skipped.prompt_version_filtered == 1
    assert v2_report.skipped.jev_failed == 0
    assert v2_report.focus_economics.invoice_count == 1
    assert v2_report.focus_economics.verification_failed_count == 0
    assert_in_delta v2_report.focus_economics.human_review_cost, 0.0, 1.0e-6
  end

  @tag :tmp_dir
  test "records exhausted Cloudflare Clef retry attempts on failed replay shadows and charges all attempts",
       %{tmp_dir: tmp_dir} do
    original = Application.get_env(:zaimu_tomo, :cloudflare)
    stub = __MODULE__.ClefRetryFailureStub

    on_exit(fn ->
      if original do
        Application.put_env(:zaimu_tomo, :cloudflare, original)
      else
        Application.delete_env(:zaimu_tomo, :cloudflare)
      end
    end)

    Application.put_env(:zaimu_tomo, :cloudflare,
      base_url: "https://api.cloudflare.test/client/v4",
      account_id: "acct-fail",
      api_token: "cf-fail-token",
      max_retries: 1,
      retry_delay_ms: 5,
      total_timeout: 2_000,
      req_options: [plug: {Req.Test, stub}]
    )

    Req.Test.set_req_test_to_shared(%{})

    Req.Test.expect(stub, 2, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(503, Jason.encode!(%{"success" => false}))
    end)

    saved_path = Path.join(tmp_dir, "clef_failed.jsonl")

    record =
      canonical_record(801, "test",
        review_status: "approved",
        ground_truth: invoice(1000, "CHF", "2026-12-01", "INV-801", "Coop", "Food"),
        run_output: invoice(1000, "CHF", "2026-12-01", "INV-801", "Coop", "Food"),
        typesafe_shadow: nil
      )

    assert {:ok, report} =
             JevThresholdSweep.evaluate_records([record],
               replay: true,
               provider: "cloudflare",
               model: "clef-2",
               save_replay: saved_path,
               verification_cost: 0.005,
               thresholds: [0.50]
             )

    assert report.replay.failed == 1
    assert report.focus_economics.verification_failed_count == 1
    assert report.focus_economics.verification_attempts == 2
    assert report.focus_economics.verification_retries == 1
    assert_in_delta report.focus_economics.verification_cost, 0.005, 1.0e-6
    assert_in_delta report.focus_economics.verification_retry_cost, 0.005, 1.0e-6

    [saved_record] =
      saved_path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    saved_shadow = get_in(saved_record, ["processing_runs", Access.at(0), "typesafe_shadow"])
    assert saved_shadow["status"] == "verification_failed"
    assert saved_shadow["attempts"] == 2
    assert saved_shadow["provider"] == "cloudflare"
    assert saved_shadow["model"] == "clef-2"
  end

  defp invoice(cents, currency, date, number, issuer, reason) do
    %{
      "amount_to_pay_cents" => cents,
      "currency" => currency,
      "invoice_date" => date,
      "invoice_number" => number,
      "issuer" => issuer,
      "reason_for_payment" => reason
    }
  end

  defp canonical_record(doc_id, split, opts) do
    review_status = Keyword.get(opts, :review_status, "approved")
    gt_val = Keyword.get(opts, :ground_truth)
    run_output = Keyword.get(opts, :run_output)
    verifier_status = Keyword.get(opts, :verifier_status, "verified")

    shadow =
      case Keyword.fetch(opts, :typesafe_shadow) do
        {:ok, explicit} ->
          explicit

        :error ->
          probs = Keyword.fetch!(opts, :field_probabilities)

          base = %{
            "status" =>
              if(Enum.any?(probs, fn {_k, v} -> v >= 0.7 end),
                do: "needs_review",
                else: "verified"
              ),
            "model" => "jev-1.14.0",
            "review_threshold" => 0.7,
            "max_error_probability" => probs |> Map.values() |> Enum.max(),
            "field_probabilities" => probs
          }

          case Keyword.get(opts, :prompt_version) do
            nil -> base
            version -> Map.put(base, "prompt_version", version)
          end
      end

    %{
      "dataset_schema_version" => 1,
      "document_type" => "invoice",
      "document_id" => doc_id,
      "inputs" => %{
        "currency_hint" => "CHF",
        "ocr" => %{"markdown" => "OCR markdown for #{doc_id}"}
      },
      "ground_truth" => %{
        "extracted_faithful" => gt_val,
        "booked_values" => gt_val,
        "field_diff" => []
      },
      "label" => %{
        "quality" => if(review_status == "rejected", do: "rejected", else: "gold_reviewed"),
        "review_status" => review_status,
        "human_thumbs" => Keyword.get(opts, :human_thumbs, true),
        "ocr_faithful" => Keyword.get(opts, :ocr_faithful, true),
        "error_tags" => []
      },
      "processing_runs" => [
        %{
          "extracted_content_id" => doc_id * 10,
          "status" => "success",
          "trace_id" => "trace-#{doc_id}",
          "extraction" => %{"output" => run_output},
          "verification" => %{"status" => verifier_status, "field_issues" => []},
          "typesafe_shadow" => shadow
        }
      ],
      "grouping" => %{
        "issuer_norm" => "issuer-#{doc_id}",
        "split" => split,
        "challenge_eval" => false
      }
    }
  end
end
