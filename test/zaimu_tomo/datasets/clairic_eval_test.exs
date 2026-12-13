defmodule ZaimuTomo.Datasets.ClairicEvalTest do
  use ExUnit.Case, async: false

  alias ZaimuTomo.Datasets.ClairicEval
  alias ZaimuTomo.Storage

  @req_stub __MODULE__

  setup {Req.Test, :verify_on_exit!}

  setup do
    original = Application.get_env(:zaimu_tomo, :clairic)

    Application.put_env(:zaimu_tomo, :clairic,
      endpoint_style: :cloudflare,
      base_url: "https://api.cloudflare.test/client/v4",
      account_id: "acct-eval",
      api_token: "token-eval",
      model: "@cf/cloudflare/clairic",
      receive_timeout: 30_000,
      max_retries: 0,
      req_options: [plug: {Req.Test, @req_stub}]
    )

    on_exit(fn ->
      if original do
        Application.put_env(:zaimu_tomo, :clairic, original)
      else
        Application.delete_env(:zaimu_tomo, :clairic)
      end
    end)

    :ok
  end

  @tag :tmp_dir
  test "compares Clairic and baseline on the same matched succeeded rows and keeps infra errors out of model regressions",
       %{tmp_dir: tmp_dir} do
    eval_path = Path.join(tmp_dir, "challenge.jsonl")
    output_path = Path.join(tmp_dir, "report/clairic.jsonl")

    rows = [
      # Row 1: Clairic fixes baseline's wrong zero-amount extraction (Clairic win)
      %{
        "document_id" => 101,
        "extracted_content_id" => 501,
        "challenge_eval" => true,
        "currency_hint" => "CHF",
        "ocr_markdown" => "DOC 101 Total $0.00",
        "ground_truth" => %{
          "amount_to_pay_cents" => 0,
          "invoice_date" => "2026-09-01",
          "invoice_number" => "INV-101",
          "currency" => "USD",
          "reason_for_payment" => "Free plan",
          "issuer" => "Cloud Corp"
        },
        "candidate_extraction" => %{
          "amount_to_pay_cents" => 1,
          "invoice_date" => "2026-09-01",
          "invoice_number" => "INV-101",
          "currency" => "USD",
          "reason_for_payment" => "Free plan",
          "issuer" => "Cloud Corp"
        },
        "human_thumbs" => false,
        "ocr_faithful" => true,
        "error_tags" => ["zero_amount_schema_bug"]
      },
      # Row 2: Baseline was exact; Clairic gets issuer wrong with lower confidence (Baseline win)
      %{
        "document_id" => 102,
        "extracted_content_id" => 502,
        "challenge_eval" => false,
        "currency_hint" => "CHF",
        "ocr_markdown" => "DOC 102 Total CHF 45.50",
        "ground_truth" => %{
          "amount_to_pay_cents" => 4550,
          "invoice_date" => "2026-09-02",
          "invoice_number" => nil,
          "currency" => "CHF",
          "reason_for_payment" => "Groceries",
          "issuer" => "Migros"
        },
        "candidate_extraction" => %{
          "amount_to_pay_cents" => 4550,
          "invoice_date" => "2026-09-02",
          "invoice_number" => nil,
          "currency" => "CHF",
          "reason_for_payment" => "Supermarket items",
          "issuer" => "Migros"
        },
        "human_thumbs" => true,
        "ocr_faithful" => true,
        "error_tags" => []
      },
      # Row 3: Clairic returns HTTP 500 -> recorded as infra error, NOT in baseline_wins or per_field
      %{
        "document_id" => 103,
        "extracted_content_id" => 503,
        "challenge_eval" => true,
        "currency_hint" => "CHF",
        "ocr_markdown" => "DOC 103 Total CHF 12.00",
        "ground_truth" => %{
          "amount_to_pay_cents" => 1200,
          "invoice_date" => "2026-09-03",
          "invoice_number" => "INV-103",
          "currency" => "CHF",
          "reason_for_payment" => nil,
          "issuer" => "SBB"
        },
        "candidate_extraction" => %{
          "amount_to_pay_cents" => 1200,
          "invoice_date" => "2026-09-03",
          "invoice_number" => "INV-103",
          "currency" => "CHF",
          "reason_for_payment" => nil,
          "issuer" => "SBB"
        },
        "human_thumbs" => true,
        "ocr_faithful" => true,
        "error_tags" => []
      },
      # Row 4: Succeeded for Clairic, but no candidate_extraction -> counted in succeeded, not matched vs baseline
      %{
        "document_id" => 104,
        "extracted_content_id" => 504,
        "challenge_eval" => false,
        "currency_hint" => "CHF",
        "ocr_markdown" => "DOC 104 Total CHF 20.00",
        "ground_truth" => %{
          "amount_to_pay_cents" => 2000,
          "invoice_date" => "2026-09-04",
          "invoice_number" => "INV-104",
          "currency" => "CHF",
          "reason_for_payment" => "Book",
          "issuer" => "Payot"
        },
        "candidate_extraction" => nil,
        "human_thumbs" => true,
        "ocr_faithful" => true,
        "error_tags" => []
      },
      # Row 5: Missing ocr_markdown -> skipped
      %{
        "document_id" => 105,
        "ground_truth" => %{"amount_to_pay_cents" => 100},
        "ocr_markdown" => nil
      }
    ]

    File.write!(eval_path, Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n")

    Req.Test.expect(@req_stub, 4, fn conn ->
      request = conn |> Req.Test.raw_body() |> Jason.decode!()

      case request["state"] do
        "DOC 101 Total $0.00" ->
          json_response(
            conn,
            200,
            cf_result(%{
              "amount_to_pay" => {0, 0.98},
              "invoice_date" => {"2026-09-01", 0.99},
              "invoice_number" => {"INV-101", 0.97},
              "currency" => {"USD", 0.99},
              "reason_for_payment" => {"Free plan", 0.95},
              "issuer" => {"Cloud Corp", 0.99}
            })
          )

        "DOC 102 Total CHF 45.50" ->
          json_response(
            conn,
            200,
            cf_result(
              %{
                "amount_to_pay" => {45.5, 0.95},
                "invoice_date" => {"2026-09-02", 0.95},
                "invoice_number" => {nil, 0.90},
                "currency" => {"CHF", 0.99},
                "reason_for_payment" => {"Food and drinks", 0.85},
                "issuer" => {"Coop", 0.40}
              },
              truncated: true
            )
          )

        "DOC 103 Total CHF 12.00" ->
          json_response(conn, 500, %{"error" => "boom"})

        "DOC 104 Total CHF 20.00" ->
          json_response(
            conn,
            200,
            cf_result(%{
              "amount_to_pay" => {20.0, 0.97},
              "invoice_date" => {"2026-09-04", 0.98},
              "invoice_number" => {"INV-104", 0.96},
              "currency" => {"CHF", 0.99},
              "reason_for_payment" => {"Book", 0.94},
              "issuer" => {"Payot", 0.99}
            })
          )
      end
    end)

    assert {:ok, summary} = ClairicEval.run(input: eval_path, output: output_path)

    assert summary.total == 5
    assert summary.evaluated == 4
    assert summary.succeeded == 3
    assert summary.errors == 1
    assert summary.error_docs == [103]
    assert summary.error_counts == %{"http_500" => 1}
    assert summary.skipped == 1
    assert summary.truncated == 1

    # Overall Clairic accuracy across all 3 succeeded rows (docs 101, 102, 104)
    assert summary.clairic_core_exact == 2
    assert summary.clairic_all_exact == 2

    # Matched Clairic vs baseline over the exact same 2 rows (docs 101 and 102):
    # doc 103 (HTTP 500) and doc 104 (no baseline) are excluded from both sides.
    assert summary.comparable_succeeded == 2
    assert summary.matched_clairic_core_exact == 1
    assert summary.matched_clairic_all_exact == 1
    assert summary.baseline_core_exact == 1
    assert summary.baseline_all_exact == 1

    assert summary.head_to_head == %{
             clairic_wins: [101],
             baseline_wins: [102],
             both_exact: 0,
             both_wrong: 0
           }

    assert summary.per_field["amount_to_pay_cents"] == %{
             clairic_correct: 2,
             baseline_correct: 1,
             total: 2
           }

    assert summary.per_field["issuer"] == %{
             clairic_correct: 1,
             baseline_correct: 2,
             total: 2
           }

    # Confidence separates correct predictions (17) from the misread issuer (0.40)
    assert summary.confidence.correct_samples == 17
    assert summary.confidence.incorrect_samples == 1
    assert summary.confidence.incorrect_mean == 0.4
    assert summary.confidence.correct_mean > 0.9

    assert summary.usage == %{input_tokens: 600, passes: 3}
    assert is_integer(summary.latency_ms.mean)

    written =
      output_path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    assert length(written) == 4
    assert Enum.map(written, & &1["document_id"]) == [101, 102, 103, 104]
    refute Map.has_key?(hd(written), "ocr_markdown")

    formatted = ClairicEval.format_summary(summary)
    assert formatted =~ "matched vs baseline (n=2"
    assert formatted =~ "clairic_win_docs:  101"
    assert formatted =~ "baseline_win_docs: 102"
    assert formatted =~ "error_docs:        103"
    assert formatted =~ "http_500=1"
  end

  @tag :tmp_dir
  test "supports concurrent evaluation while preserving deterministic output order",
       %{tmp_dir: tmp_dir} do
    eval_path = Path.join(tmp_dir, "concurrent.jsonl")
    output_path = Path.join(tmp_dir, "concurrent-out.jsonl")

    rows =
      for doc_id <- 1..3 do
        %{
          "document_id" => doc_id,
          "currency_hint" => "CHF",
          "ocr_markdown" => "DOC #{doc_id}",
          "ground_truth" => %{
            "amount_to_pay_cents" => doc_id * 1000,
            "invoice_date" => "2026-09-0#{doc_id}",
            "invoice_number" => "INV-#{doc_id}",
            "currency" => "CHF",
            "reason_for_payment" => "Item #{doc_id}",
            "issuer" => "Vendor #{doc_id}"
          }
        }
      end

    File.write!(eval_path, Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n")

    Req.Test.set_req_test_to_shared(%{})

    Req.Test.expect(@req_stub, 3, fn conn ->
      request = conn |> Req.Test.raw_body() |> Jason.decode!()
      "DOC " <> id_str = request["state"]
      id = String.to_integer(id_str)

      json_response(
        conn,
        200,
        cf_result(%{
          "amount_to_pay" => {id * 10.0, 0.99},
          "invoice_date" => {"2026-09-0#{id}", 0.99},
          "invoice_number" => {"INV-#{id}", 0.99},
          "currency" => {"CHF", 0.99},
          "reason_for_payment" => {"Item #{id}", 0.99},
          "issuer" => {"Vendor #{id}", 0.99}
        })
      )
    end)

    assert {:ok, summary} =
             ClairicEval.run(input: eval_path, output: output_path, concurrency: 2)

    assert summary.concurrency == 2
    assert summary.succeeded == 3
    assert summary.clairic_core_exact == 3

    written_ids =
      output_path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&(Jason.decode!(&1) |> Map.fetch!("document_id")))

    assert written_ids == [1, 2, 3]
  end

  test "reads eval JSONL from S3 storage and respects limit and dry_run" do
    key = "datasets/v001/exports/eval/representative.jsonl"

    rows = [
      %{
        "document_id" => 1,
        "currency_hint" => "CHF",
        "ocr_markdown" => "Invoice 1",
        "ground_truth" => %{
          "amount_to_pay_cents" => 1000,
          "invoice_date" => "2026-09-01",
          "invoice_number" => "1",
          "currency" => "CHF",
          "reason_for_payment" => "A",
          "issuer" => "Vendor A"
        }
      },
      %{
        "document_id" => 2,
        "currency_hint" => "CHF",
        "ocr_markdown" => "Invoice 2",
        "ground_truth" => %{
          "amount_to_pay_cents" => 2000,
          "invoice_date" => "2026-09-02",
          "invoice_number" => "2",
          "currency" => "CHF",
          "reason_for_payment" => "B",
          "issuer" => "Vendor B"
        }
      }
    ]

    assert {:ok, _} =
             Storage.put_object(
               key,
               Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n"
             )

    assert {:ok, summary} = ClairicEval.run(s3_key: key, limit: 1, dry_run: true)
    assert summary.dry_run == true
    assert summary.source == "s3://#{key}"
    assert summary.total == 2
    assert summary.evaluated == 1
    assert summary.skipped == 0
    assert ClairicEval.format_summary(summary) =~ "(dry run)"
  end

  @tag :tmp_dir
  test "returns errors for missing source, invalid JSONL, invalid limit, or invalid concurrency",
       %{tmp_dir: tmp_dir} do
    assert {:error, :missing_source} = ClairicEval.run([])

    bad_path = Path.join(tmp_dir, "bad.jsonl")
    File.write!(bad_path, "{not valid json\n")
    assert {:error, {:invalid_jsonl, 1}} = ClairicEval.run(input: bad_path)

    good_path = Path.join(tmp_dir, "empty.jsonl")
    File.write!(good_path, "")
    assert {:error, :invalid_limit} = ClairicEval.run(input: good_path, limit: 0)
    assert {:error, :invalid_concurrency} = ClairicEval.run(input: good_path, concurrency: 0)
    assert {:error, :invalid_splits} = ClairicEval.run(input: good_path, splits: "bogus")
    assert {:error, :missing_version} = ClairicEval.run(from_s3: true)
  end

  @tag :tmp_dir
  test "evaluates canonical.jsonl with split filtering, computes harness and p_null/confidence calibration sweeps, and supports offline from_report",
       %{tmp_dir: tmp_dir} do
    canonical_path = Path.join(tmp_dir, "canonical.jsonl")
    output_path = Path.join(tmp_dir, "clairic-cal.jsonl")

    canonical_rows = [
      # Train row 1: missing currency + swapped Swiss dot date + strict p_null on ZVV ticket ID
      %{
        "document_id" => 201,
        "document" => %{"filename" => "zvv.pdf"},
        "grouping" => %{"split" => "train", "challenge_eval" => false},
        "label" => %{
          "review_status" => "approved",
          "human_thumbs" => true,
          "ocr_faithful" => true,
          "error_tags" => []
        },
        "inputs" => %{
          "currency_hint" => "CHF",
          "ocr" => %{"markdown" => "ZVV Ticket zvv36128738\nDatum: 04.03.2026\nTotal 12.40"}
        },
        "ground_truth" => %{
          "extracted_faithful" => %{
            "amount_to_pay_cents" => 1240,
            "invoice_date" => "2026-03-04",
            "invoice_number" => "zvv36128738",
            "currency" => "CHF",
            "reason_for_payment" => "ZVV Ticket",
            "issuer" => "ZVV"
          }
        },
        "processing_runs" => [
          %{
            "extracted_content_id" => 901,
            "status" => "success",
            "extraction" => %{
              "output" => %{
                "amount_to_pay_cents" => 1240,
                "invoice_date" => "2026-03-04",
                "invoice_number" => "zvv36128738",
                "currency" => "CHF",
                "reason_for_payment" => "ZVV Ticket",
                "issuer" => "ZVV"
              }
            }
          }
        ]
      },
      # Validation row 2: truly numberless receipt where high p_null (0.92) correctly yields nil
      %{
        "document_id" => 202,
        "document" => %{"filename" => "migros.pdf"},
        "grouping" => %{"split" => "validation", "challenge_eval" => false},
        "label" => %{
          "review_status" => "amended",
          "human_thumbs" => true,
          "ocr_faithful" => true,
          "error_tags" => []
        },
        "inputs" => %{
          "currency_hint" => "CHF",
          "ocr" => %{"markdown" => "Migros\n15.05.2026\nTotal CHF 18.50"}
        },
        "ground_truth" => %{
          "extracted_faithful" => %{
            "amount_to_pay_cents" => 1850,
            "invoice_date" => "2026-05-15",
            "invoice_number" => nil,
            "currency" => "CHF",
            "reason_for_payment" => "Groceries",
            "issuer" => "Migros"
          }
        },
        "processing_runs" => [
          %{
            "extracted_content_id" => 902,
            "status" => "success",
            "extraction" => %{
              "output" => %{
                "amount_to_pay_cents" => 1850,
                "invoice_date" => "2026-05-15",
                "invoice_number" => nil,
                "currency" => "CHF",
                "reason_for_payment" => "Groceries",
                "issuer" => "Migros"
              }
            }
          }
        ]
      },
      # Test row 3: excluded by splits: "train,validation"
      %{
        "document_id" => 203,
        "document" => %{"filename" => "cafe.pdf"},
        "grouping" => %{"split" => "test", "challenge_eval" => false},
        "label" => %{"review_status" => "approved", "ocr_faithful" => true},
        "inputs" => %{"currency_hint" => "CHF", "ocr" => %{"markdown" => "Test split invoice"}},
        "ground_truth" => %{
          "extracted_faithful" => %{
            "amount_to_pay_cents" => 500,
            "invoice_date" => "2026-06-01",
            "invoice_number" => "T-1",
            "currency" => "CHF",
            "reason_for_payment" => "Coffee",
            "issuer" => "Cafe"
          }
        },
        "processing_runs" => []
      }
    ]

    File.write!(canonical_path, Enum.map_join(canonical_rows, "\n", &Jason.encode!/1) <> "\n")

    Req.Test.expect(@req_stub, 2, fn conn ->
      request = conn |> Req.Test.raw_body() |> Jason.decode!()

      if String.contains?(request["state"], "zvv36128738") do
        body =
          cf_result(%{
            "amount_to_pay" => {12.4, 0.99},
            "invoice_date" => {"2026-04-03", 0.92},
            "invoice_number" => {nil, 0.88},
            "currency" => {nil, 0.95},
            "reason_for_payment" => {"ZVV Ticket", 0.95},
            "issuer" => {"ZVV", 0.98}
          })
          |> put_in(["result", "answers", "invoice_number", "p_null"], 0.62)
          |> put_in(["result", "answers", "invoice_number", "guess"], "zvv36128738")

        json_response(conn, 200, body)
      else
        body =
          cf_result(%{
            "amount_to_pay" => {18.5, 0.99},
            "invoice_date" => {"2026-05-15", 0.99},
            "invoice_number" => {nil, 0.85},
            "currency" => {"CHF", 0.99},
            "reason_for_payment" => {"Groceries", 0.94},
            "issuer" => {"Migros", 0.99}
          })
          |> put_in(["result", "answers", "invoice_number", "p_null"], 0.92)
          |> put_in(["result", "answers", "invoice_number", "guess"], "18.50")

        json_response(conn, 200, body)
      end
    end)

    assert {:ok, summary} =
             ClairicEval.run(
               input: canonical_path,
               splits: "train,validation",
               output: output_path
             )

    assert summary.total == 3
    assert summary.evaluated == 2
    assert summary.skipped == 1
    assert summary.succeeded == 2
    assert summary.comparable_succeeded == 2

    # Harness repaired both currency (hint_fallback) and swapped dot-date (dd_mm_dot_fix) on doc 201
    assert summary.harness["currency:hint_fallback"] == %{fired: 1, correct: 1}
    assert summary.harness["invoice_date:dd_mm_dot_fix"] == %{fired: 1, correct: 1}
    assert summary.per_field["currency"].clairic_correct == 2
    assert summary.per_field["invoice_date"].clairic_correct == 2
    assert summary.field_diagnostics.invoice_number_modes.missed_as_nil == 1
    assert summary.field_diagnostics.invoice_number_modes.missed_as_nil_with_guess == 1

    # At 0.90, doc 201 (invoice_number conf 0.88) escalates -> 0 escaped errors, 100% error recall
    sweep_90 = Enum.find(summary.confidence_sweep, &(&1.threshold == 0.90))
    assert sweep_90.escaped_errors == 0
    assert sweep_90.error_recall == 1.0

    # p_null sweep: at 0.70, doc 201 (p_null 0.62, guess matches gt) is recovered (+1)
    # while doc 202 (p_null 0.92) stays nil -> net +1, projected 2/2 (100%)
    p_null_70 = Enum.find(summary.invoice_number_p_null_sweep, &(&1.threshold == 0.70))
    assert p_null_70.base_correct == 1
    assert p_null_70.recovered_correct == 1
    assert p_null_70.recovered_wrong == 0
    assert p_null_70.net_gain == 1
    assert p_null_70.projected_correct == 2

    # At 0.95, doc 202 (p_null 0.92, gt nil) introduces 1 FP -> net 0
    p_null_95 = Enum.find(summary.invoice_number_p_null_sweep, &(&1.threshold == 0.95))
    assert p_null_95.recovered_correct == 1
    assert p_null_95.recovered_wrong == 1
    assert p_null_95.net_gain == 0

    # Raw guess string must never appear in fields or invoice_number_eval in written JSONL
    written =
      output_path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    doc_201_row = Enum.find(written, &(&1["document_id"] == 201))
    refute Map.has_key?(doc_201_row["fields"]["invoice_number"], "guess")
    refute Map.has_key?(doc_201_row["invoice_number_eval"], "guess")
    assert doc_201_row["invoice_number_eval"]["guess_matches_gt"] == true

    # Offline from_report re-aggregates with zero HTTP requests
    assert {:ok, offline} = ClairicEval.run(from_report: output_path)
    assert offline.endpoint_style == :offline_report
    assert offline.succeeded == 2
    assert offline.harness == summary.harness
    assert offline.invoice_number_p_null_sweep == summary.invoice_number_p_null_sweep

    # Offline from_report + input backfills baseline and document_id on legacy nil-baseline reports
    stripped_path = Path.join(tmp_dir, "stripped-report.jsonl")

    stripped_rows =
      Enum.map(written, fn row ->
        row
        |> Map.put("document_id", nil)
        |> Map.put("baseline", nil)
        |> Map.put("baseline_diffs", nil)
        |> Map.put("baseline_core_exact", false)
        |> Map.put("baseline_all_exact", false)
      end)

    File.write!(stripped_path, Enum.map_join(stripped_rows, "\n", &Jason.encode!/1) <> "\n")

    assert {:ok, backfilled} =
             ClairicEval.run(from_report: stripped_path, input: canonical_path)

    assert backfilled.comparable_succeeded == 2
    assert backfilled.baseline_core_exact == 2
    assert backfilled.head_to_head.baseline_wins == [201]

    # Offline from_report supports split filtering
    assert {:ok, train_only} = ClairicEval.run(from_report: output_path, splits: "train")
    assert train_only.evaluated == 1
    assert train_only.skipped == 1

    formatted = ClairicEval.format_summary(summary)
    assert formatted =~ "clairic per-field breakdown (all succeeded):"
    assert formatted =~ "invoice_number misses:"
    assert formatted =~ "harness interventions:"
    assert formatted =~ "confidence cascade sweep (core fields):"
    assert formatted =~ "invoice_number p_null recovery sweep:"
  end

  defp cf_result(field_tuples, opts \\ []) do
    answers =
      Map.new(field_tuples, fn {key, {value, confidence}} ->
        {key,
         %{
           "value" => value,
           "confidence" => confidence,
           "p_null" => if(is_nil(value), do: 0.95, else: 0.01),
           "valid" => true,
           "complete" => true
         }}
      end)

    %{
      "success" => true,
      "result" => %{
        "model" => "clairic",
        "answers" => answers,
        "truncated" => Keyword.get(opts, :truncated, false),
        "usage" => %{"input_tokens" => 200, "output_tokens" => 0, "passes" => 1}
      }
    }
  end

  defp json_response(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end
end
