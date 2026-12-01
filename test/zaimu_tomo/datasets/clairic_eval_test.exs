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
