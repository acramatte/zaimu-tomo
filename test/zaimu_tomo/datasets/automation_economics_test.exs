defmodule ZaimuTomo.Datasets.AutomationEconomicsTest do
  use ExUnit.Case, async: true

  alias ZaimuTomo.Datasets.AutomationEconomics
  alias ZaimuTomo.Datasets.CostModel
  alias ZaimuTomo.Datasets.Exporters
  alias ZaimuTomo.Datasets.ThresholdPolicy

  describe "CostModel.parse_config/1" do
    test "returns sensible defaults and parses hourly labor rate + review minutes" do
      assert {:ok, default} = CostModel.parse_config([])
      assert default.human_review_cost == 1.0
      assert default.human_amend_cost == 1.0
      assert default.escaped_error_cost == 0.0
      assert default.ocr_cost_per_page == 0.0
      assert default.calibrate_by == :f2
      assert default.rank_by == :f2

      assert {:ok, from_hourly} =
               CostModel.parse_config(
                 human_hourly_rate: "60",
                 human_review_minutes: "1.5",
                 human_amend_cost: "2.50",
                 ocr_cost_per_page: "0.001",
                 escaped_error_cost: "15",
                 model_price: "clef-2=0.0003",
                 model_price: "prod_verifier=0.50/1.50",
                 calibrate_by: "cost",
                 rank_by: "cost",
                 min_recall: "0.95"
               )

      assert_in_delta from_hourly.human_review_cost, 1.5, 1.0e-6
      assert_in_delta from_hourly.human_amend_cost, 2.5, 1.0e-6
      assert_in_delta from_hourly.ocr_cost_per_page, 0.001, 1.0e-6
      assert_in_delta from_hourly.escaped_error_cost, 15.0, 1.0e-6
      assert from_hourly.model_pricing["clef-2"] == %{per_call: 0.0003}

      assert from_hourly.model_pricing["prod_verifier"] == %{
               input_per_1m: 0.5,
               output_per_1m: 1.5
             }

      assert from_hourly.calibrate_by == :cost
      assert from_hourly.rank_by == :cost
      assert from_hourly.min_recall == 0.95
    end

    test "rejects conflicting human cost options, invalid model prices, and unconstrained cost calibration" do
      assert {:error, :conflicting_human_review_cost} =
               CostModel.parse_config(
                 human_review_cost: 1.0,
                 human_hourly_rate: 60.0,
                 human_review_minutes: 1.0
               )

      assert {:error, :incomplete_human_rate_config} =
               CostModel.parse_config(human_hourly_rate: 60.0)

      assert {:error, {:invalid_model_price, "bad"}} =
               CostModel.parse_config(model_price: "bad")

      assert {:error, {:invalid_model_price, "m=-1"}} =
               CostModel.parse_config(model_price: "m=-1")

      assert {:error, :unconstrained_cost_calibration} =
               CostModel.parse_config(calibrate_by: :cost)

      assert {:ok, _cfg} =
               CostModel.parse_config(calibrate_by: :cost, min_recall: 0.9)

      assert {:ok, _cfg} =
               CostModel.parse_config(calibrate_by: :cost, escaped_error_cost: 10.0)
    end
  end

  describe "evaluate_decision/4 and evaluate_verifier_baseline/3" do
    test "accounts for extraction, OCR pages, extraction & verification retries, failures, human amend vs review, and escaped errors" do
      {:ok, cfg} =
        CostModel.parse_config(
          human_review_cost: 1.0,
          human_amend_cost: 2.0,
          escaped_error_cost: 10.0,
          ocr_cost_per_page: 0.001,
          model_pricing: %{"clef-2" => 0.0005}
        )

      # Doc 1: TN (clean, unflagged), 2 pages, 1 extraction retry (2 total runs), 1 verif attempt
      tn_sample = %{
        has_error?: false,
        field_probabilities: %{"amount_to_pay_cents" => 0.05},
        shadow: %{"model" => "clef-2", "attempts" => 1},
        extraction_meta: %{
          page_count: 2,
          attempts: 2,
          attempt_records: [%{cost: 0.004, usage: nil}, %{cost: 0.004, usage: nil}]
        }
      }

      # Doc 2: FP (clean, flagged), 1 page, 1 extraction attempt, 1 verification retry (2 attempts)
      fp_sample = %{
        has_error?: false,
        field_probabilities: %{"amount_to_pay_cents" => 0.80},
        shadow: %{"model" => "clef-2", "attempts" => 2},
        extraction_meta: %{
          page_count: 1,
          attempts: 1,
          attempt_records: [%{cost: 0.003, usage: nil}]
        }
      }

      # Doc 3: TP (error, flagged -> human_amend_cost), 1 page
      tp_sample = %{
        has_error?: true,
        field_probabilities: %{"amount_to_pay_cents" => 0.90},
        shadow: %{"model" => "clef-2", "attempts" => 1},
        extraction_meta: %{
          page_count: 1,
          attempts: 1,
          attempt_records: [%{cost: 0.003, usage: nil}]
        }
      }

      # Doc 4: FN (error, missed -> escaped_error_cost, NOT counted as correctly automated)
      fn_sample = %{
        has_error?: true,
        field_probabilities: %{"amount_to_pay_cents" => 0.10},
        shadow: %{"model" => "clef-2", "attempts" => 1},
        extraction_meta: %{
          page_count: 1,
          attempts: 1,
          attempt_records: [%{cost: 0.003, usage: nil}]
        }
      }

      # Doc 5: verification_failed on clean invoice -> human_review_cost ($1.00), 2 failed attempts
      failed_clean = %{
        has_error?: false,
        shadow: %{"model" => "clef-2", "status" => "verification_failed", "attempts" => 2},
        extraction_meta: %{
          page_count: 1,
          attempts: 1,
          attempt_records: [%{cost: 0.003, usage: nil}]
        }
      }

      # Doc 6: verification_failed on invoice with real error -> human_amend_cost ($2.00)
      failed_error = %{
        has_error?: true,
        shadow: %{"model" => "clef-2", "status" => "verification_failed", "attempts" => 1},
        extraction_meta: %{
          page_count: 1,
          attempts: 1,
          attempt_records: [%{cost: 0.003, usage: nil}]
        }
      }

      econ =
        AutomationEconomics.evaluate_decision(
          [tn_sample, fp_sample, tp_sample, fn_sample],
          0.5,
          cfg,
          failed_samples: [failed_clean, failed_error]
        )

      assert econ.invoice_count == 6
      assert econ.evaluated_count == 4
      assert econ.verification_failed_count == 2
      assert econ.correctly_automated_count == 1
      assert_in_delta econ.correctly_automated_rate, 1 / 6, 1.0e-6
      assert econ.human_reviewed_count == 4
      assert_in_delta econ.human_review_rate, 4 / 6, 1.0e-6
      assert econ.escaped_error_count == 1
      assert_in_delta econ.escaped_error_rate, 1 / 6, 1.0e-6
      assert_in_delta econ.auto_approved_error_rate, 0.5, 1.0e-6

      assert econ.extraction_attempts == 7
      assert econ.extraction_retries == 1
      assert econ.verification_attempts == 8
      assert econ.verification_retries == 2

      # Extraction initial: (0.004 + 0.002) + 5 * (0.003 + 0.001) = 0.006 + 0.020 = 0.026
      assert_in_delta econ.extraction_cost, 0.026, 1.0e-6
      # Extraction retry: Doc 1 retry = 0.004 + 0.002 = 0.006
      assert_in_delta econ.extraction_retry_cost, 0.006, 1.0e-6
      # Verification initial: 6 * 0.0005 = 0.003
      assert_in_delta econ.verification_cost, 0.003, 1.0e-6
      # Verification retry: 2 retries * 0.0005 = 0.001
      assert_in_delta econ.verification_retry_cost, 0.001, 1.0e-6
      assert_in_delta econ.retry_cost, 0.007, 1.0e-6

      # Human review: 1 FP ($1) + 1 TP ($2 amend) + 1 failed_clean ($1) + 1 failed_error ($2 amend) = $6.00
      assert_in_delta econ.human_review_cost, 6.0, 1.0e-6
      # Escaped error: 1 FN ($10)
      assert_in_delta econ.escaped_error_cost, 10.0, 1.0e-6

      expected_total = 0.026 + 0.003 + 0.007 + 6.0 + 10.0
      assert_in_delta econ.total_cost, expected_total, 1.0e-6
      assert_in_delta econ.cost_per_invoice, expected_total / 6, 1.0e-6
      assert_in_delta econ.cost_per_correctly_automated, expected_total, 1.0e-6
      assert econ.pricing_complete? == true
      assert econ.cost_coverage.extraction_priced == 6
      assert econ.cost_coverage.verification_priced == 6
      assert AutomationEconomics.format_coverage(econ) == "E:6/6 V:6/6"
    end

    test "distinguishes explicit zero pricing from missing pricing/usage" do
      {:ok, token_cfg} =
        CostModel.parse_config(
          human_review_cost: 1.0,
          model_price: "m1=1.0/2.0"
        )

      missing_usage_sample = %{
        has_error?: false,
        field_probabilities: %{"amount_to_pay_cents" => 0.1},
        shadow: %{"model" => "m1", "attempts" => 1},
        extraction_meta: %{}
      }

      econ_missing = AutomationEconomics.evaluate_decision([missing_usage_sample], 0.5, token_cfg)
      assert econ_missing.pricing_complete? == false
      assert econ_missing.cost_coverage.verification_priced == 0
      assert is_nil(econ_missing.cost_per_correctly_automated)

      {:ok, free_cfg} =
        CostModel.parse_config(
          human_review_cost: 1.0,
          model_price: "m1=0.0"
        )

      econ_free = AutomationEconomics.evaluate_decision([missing_usage_sample], 0.5, free_cfg)
      assert econ_free.pricing_complete? == true
      assert econ_free.cost_coverage.verification_priced == 1
      assert_in_delta econ_free.cost_per_correctly_automated, 0.0, 1.0e-6
    end

    test "returns nil cost_per_correctly_automated when zero invoices are correctly automated" do
      {:ok, cfg} = CostModel.parse_config(human_review_cost: 1.0, verification_cost: 0.01)

      sample = %{
        has_error?: false,
        field_probabilities: %{"amount_to_pay_cents" => 0.9},
        shadow: %{"model" => "m1"},
        extraction_meta: %{}
      }

      econ = AutomationEconomics.evaluate_decision([sample], 0.5, cfg)
      assert econ.correctly_automated_count == 0
      assert econ.pricing_complete? == true
      assert is_nil(econ.cost_per_correctly_automated)
    end
  end

  describe "retry accounting regressions" do
    test "does not double-charge when Langfuse initial_cost is missing and retry costs $0.04" do
      {:ok, cfg} = CostModel.parse_config(human_review_cost: 1.0)

      verif_meta =
        AutomationEconomics.extract_verifier_meta(%{
          "status" => "verified",
          "attempts" => 2,
          "cost" => 0.04,
          "initial_cost" => nil,
          "retry_cost" => 0.04,
          "attempt_records" => [
            %{"cost" => nil, "usage" => nil},
            %{"cost" => 0.04, "usage" => nil}
          ]
        })

      sample = %{
        has_error?: false,
        verifier_status: "verified",
        verifier_flagged?: false,
        extraction_meta: %{
          attempts: 1,
          page_count: 1,
          attempt_records: [%{cost: 0.01, usage: nil}]
        },
        verifier_meta: verif_meta
      }

      econ = AutomationEconomics.evaluate_verifier_baseline([sample], cfg)
      assert econ.verification_attempts == 2
      assert econ.verification_retries == 1
      assert_in_delta econ.verification_cost, 0.0, 1.0e-6
      assert_in_delta econ.verification_retry_cost, 0.04, 1.0e-6
      assert_in_delta econ.verification_cost + econ.verification_retry_cost, 0.04, 1.0e-6
      assert econ.pricing_complete? == false
      assert is_nil(econ.cost_per_correctly_automated)
    end

    test "preserves token usage across all 3 extraction runs identically in canonical and exported eval records" do
      {:ok, cfg} =
        CostModel.parse_config(
          human_review_cost: 1.0,
          model_price: "extractor=1.0/0.0",
          verification_cost: 0.0
        )

      canonical = %{
        "document_id" => 77,
        "document" => %{"page_count" => 1},
        "processing_runs" => [
          %{
            "status" => "failed",
            "extraction" => %{"usage" => %{"input_tokens" => 500, "output_tokens" => 0}}
          },
          %{
            "status" => "failed",
            "extraction" => %{"usage" => %{"input_tokens" => 500, "output_tokens" => 0}}
          },
          %{
            "status" => "success",
            "extraction" => %{
              "model" => "extractor",
              "usage" => %{"input_tokens" => 500, "output_tokens" => 0}
            }
          }
        ]
      }

      canonical_meta = AutomationEconomics.extract_extraction_meta(canonical)
      latest_run = List.last(canonical["processing_runs"])

      exported_eval = %{
        "document_id" => 77,
        "page_count" => 1,
        "baseline_extraction" =>
          AutomationEconomics.export_extraction_summary(canonical, latest_run)
      }

      exported_meta = AutomationEconomics.extract_extraction_meta(exported_eval)

      assert canonical_meta == exported_meta
      assert canonical_meta.attempts == 3
      assert length(canonical_meta.attempt_records) == 3

      sample = %{
        has_error?: false,
        field_probabilities: %{"amount_to_pay_cents" => 0.05},
        shadow: %{"model" => "m1", "attempts" => 1},
        extraction_meta: exported_meta
      }

      econ = AutomationEconomics.evaluate_decision([sample], 0.5, cfg)
      assert econ.extraction_attempts == 3
      assert econ.extraction_retries == 2
      assert_in_delta econ.extraction_cost, 0.0005, 1.0e-9
      assert_in_delta econ.extraction_retry_cost, 0.0010, 1.0e-9
      assert_in_delta econ.extraction_cost + econ.extraction_retry_cost, 0.0015, 1.0e-9
      assert econ.pricing_complete? == true
    end

    test "applies OCR retry pricing across 3 OCR attempts even when extraction_retry_cost is 0" do
      {:ok, cfg} =
        CostModel.parse_config(
          human_review_cost: 1.0,
          ocr_cost_per_page: 0.01,
          extraction_cost: 0.0,
          extraction_retry_cost: 0.0,
          verification_cost: 0.0
        )

      sample = %{
        has_error?: false,
        field_probabilities: %{"amount_to_pay_cents" => 0.05},
        shadow: %{"model" => "m1", "attempts" => 1},
        extraction_meta: %{
          page_count: 1,
          attempts: 3,
          attempt_records: List.duplicate(%{cost: nil, usage: nil}, 3)
        }
      }

      econ = AutomationEconomics.evaluate_decision([sample], 0.5, cfg)
      assert_in_delta econ.extraction_cost, 0.01, 1.0e-9
      assert_in_delta econ.extraction_retry_cost, 0.02, 1.0e-9
      assert_in_delta econ.extraction_cost + econ.extraction_retry_cost, 0.03, 1.0e-9
    end

    test "preserves explicit zero verification attempts when production enqueue fails" do
      {:ok, cfg} =
        CostModel.parse_config(
          human_review_cost: 1.0,
          model_price: "prod_verifier=0.05"
        )

      verif_meta =
        AutomationEconomics.extract_verifier_meta(%{
          "status" => "verification_failed",
          "error" => "enqueue_failed",
          "attempts" => 0
        })

      assert verif_meta.attempts == 0
      assert verif_meta.attempt_records == []

      sample = %{
        has_error?: false,
        verifier_status: "verification_failed",
        verifier_flagged?: true,
        extraction_meta: %{
          attempts: 1,
          page_count: 1,
          attempt_records: [%{cost: 0.01, usage: nil}]
        },
        verifier_meta: verif_meta
      }

      econ = AutomationEconomics.evaluate_verifier_baseline([sample], cfg)
      assert econ.verification_attempts == 0
      assert econ.verification_retries == 0
      assert_in_delta econ.verification_cost, 0.0, 1.0e-9
      assert_in_delta econ.verification_retry_cost, 0.0, 1.0e-9
      assert econ.pricing_complete? == true
    end

    test "prices multi-attempt Langfuse verifier observations without double-counting retry tokens or costs" do
      {:ok, cfg} =
        CostModel.parse_config(
          human_review_cost: 1.0,
          model_pricing: %{"prod_verifier" => "1.0/2.0"}
        )

      verif_meta =
        AutomationEconomics.extract_verifier_meta(%{
          "model" => "meta/muse-ember-1.1",
          "status" => "verified",
          "attempts" => 2,
          "usage" => %{"input_tokens" => 3_000, "output_tokens" => 4_000},
          "initial_usage" => %{"input_tokens" => 1_000, "output_tokens" => 1_000},
          "retry_usage" => %{"input_tokens" => 2_000, "output_tokens" => 3_000}
        })

      sample = %{
        has_error?: false,
        verifier_status: "verified",
        verifier_flagged?: false,
        extraction_meta: %{
          attempts: 1,
          page_count: 1,
          attempt_records: [%{cost: 0.005, usage: nil}]
        },
        verifier_meta: verif_meta
      }

      econ = AutomationEconomics.evaluate_verifier_baseline([sample], cfg)

      assert_in_delta econ.verification_cost, 0.003, 1.0e-6
      assert_in_delta econ.verification_retry_cost, 0.008, 1.0e-6
      assert econ.verification_retries == 1
      assert econ.correctly_automated_count == 1
      assert_in_delta econ.cost_per_correctly_automated, 0.005 + 0.003 + 0.008, 1.0e-6
    end
  end

  describe "ThresholdPolicy.choose_threshold/3" do
    test "returns nil for cost calibration when there are zero positives or when every candidate has undefined $/Auto" do
      {:ok, cfg} =
        CostModel.parse_config(
          calibrate_by: :cost,
          max_escaped_error_rate: 0.0
        )

      rows_with_defined_cost = [
        %{
          threshold: 0.5,
          recall: nil,
          fpr: 0.0,
          f2: nil,
          economics: %{
            escaped_error_rate: 0.0,
            cost_per_correctly_automated: 0.02,
            total_cost: 0.02,
            pricing_complete?: true
          }
        },
        %{
          threshold: 0.8,
          recall: nil,
          fpr: 0.0,
          f2: nil,
          economics: %{
            escaped_error_rate: 0.0,
            cost_per_correctly_automated: 0.02,
            total_cost: 0.02,
            pricing_complete?: true
          }
        }
      ]

      # Zero positives -> must return nil, never pick 0.8
      assert is_nil(ThresholdPolicy.choose_threshold(rows_with_defined_cost, 0, cfg))

      rows_all_zero_tn = [
        %{
          threshold: 0.5,
          recall: 1.0,
          fpr: 1.0,
          f2: 0.8,
          economics: %{
            escaped_error_rate: 0.0,
            cost_per_correctly_automated: nil,
            total_cost: 2.0,
            pricing_complete?: true
          }
        },
        %{
          threshold: 0.8,
          recall: 1.0,
          fpr: 1.0,
          f2: 0.8,
          economics: %{
            escaped_error_rate: 0.0,
            cost_per_correctly_automated: nil,
            total_cost: 2.0,
            pricing_complete?: true
          }
        }
      ]

      # Undefined $/Auto everywhere -> must return nil, never pick 0.8
      assert is_nil(ThresholdPolicy.choose_threshold(rows_all_zero_tn, 1, cfg))

      rows_unpriced = [
        %{
          threshold: 0.5,
          recall: 1.0,
          fpr: 0.0,
          f2: 1.0,
          economics: %{
            escaped_error_rate: 0.0,
            cost_per_correctly_automated: nil,
            total_cost: 1.0,
            pricing_complete?: false
          }
        }
      ]

      assert is_nil(ThresholdPolicy.choose_threshold(rows_unpriced, 1, cfg))
    end
  end

  describe "Exporters integration" do
    @tag :tmp_dir
    test "exported eval JSONL carries identical extraction attempt_records for multi-run records",
         %{tmp_dir: tmp_dir} do
      canonical_path = Path.join(tmp_dir, "canonical.jsonl")
      out_dir = Path.join(tmp_dir, "out")

      gt = %{
        "amount_to_pay_cents" => 1000,
        "currency" => "CHF",
        "invoice_date" => "2026-11-01",
        "invoice_number" => "INV-1",
        "issuer" => "Coop",
        "reason_for_payment" => "Food"
      }

      canonical = %{
        "dataset_schema_version" => 1,
        "document_type" => "invoice",
        "document_id" => 99,
        "document" => %{
          "filename" => "doc_99.pdf",
          "mime_type" => "application/pdf",
          "s3_key" => "documents/doc_99.pdf",
          "s3_exists" => true,
          "content_sha256" => "abc",
          "file_matches_posted_snapshot" => true,
          "page_count" => 1
        },
        "inputs" => %{
          "currency_hint" => "CHF",
          "ocr" => %{"markdown" => "Total CHF 10.00", "pages" => []}
        },
        "ground_truth" => %{"extracted_faithful" => gt, "booked_values" => gt, "field_diff" => []},
        "label" => %{
          "quality" => "gold_reviewed",
          "review_status" => "approved",
          "human_thumbs" => true,
          "ocr_faithful" => true,
          "error_tags" => []
        },
        "processing_runs" => [
          %{
            "status" => "failed",
            "extraction" => %{"usage" => %{"input_tokens" => 500, "output_tokens" => 0}}
          },
          %{
            "status" => "failed",
            "extraction" => %{"usage" => %{"input_tokens" => 500, "output_tokens" => 0}}
          },
          %{
            "status" => "success",
            "extraction" => %{
              "model" => "extractor",
              "output" => gt,
              "usage" => %{"input_tokens" => 500, "output_tokens" => 0}
            },
            "verification" => %{"status" => "verified", "field_issues" => []},
            "typesafe_shadow" => %{"status" => "verified", "field_probabilities" => %{}}
          }
        ],
        "grouping" => %{"issuer_norm" => "coop", "split" => "test", "challenge_eval" => false}
      }

      File.write!(canonical_path, Jason.encode!(canonical) <> "\n")

      assert {:ok, _} =
               Exporters.export(
                 input: canonical_path,
                 output_dir: out_dir,
                 synthetic_negatives: 0
               )

      [eval_row] =
        Path.join(out_dir, "eval/representative.jsonl")
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      assert AutomationEconomics.extract_extraction_meta(eval_row) ==
               AutomationEconomics.extract_extraction_meta(canonical)
    end
  end
end
