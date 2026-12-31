defmodule ZaimuTomo.Datasets.ExtractorEvalTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.ZaimuTomo.Dataset.EvalExtractor
  alias ZaimuTomo.Datasets.ExtractorEval
  alias ZaimuTomo.Datasets.ExtractorEval.Scoring
  alias ZaimuTomo.DocumentProcessing.ExtractedData

  describe "Scoring.issuer_hygiene_violations/1 and normalize_issuer_loose/1" do
    test "flags leaked postal addresses, IBANs, VAT/UIDs, emails, phone numbers, and newlines" do
      assert :postal_address in Scoring.issuer_hygiene_violations(
               "Swisscom (Suisse) SA, Alte Tiefenaustrasse 6, 3048 Worblaufen"
             )

      assert :postal_address in Scoring.issuer_hygiene_violations("Example AG, CH-8001 Zürich")
      assert :postal_address in Scoring.issuer_hygiene_violations("Acme SA, Rue du Lac 12")
      assert :postal_address in Scoring.issuer_hygiene_violations("Vendor AG, Postfach 410")
      assert :multiline in Scoring.issuer_hygiene_violations("Anthropic, PBC\n548 Market St")
      assert :email in Scoring.issuer_hygiene_violations("Acme SA billing@acme.ch")
      assert :iban in Scoring.issuer_hygiene_violations("Acme SA CH93 0076 2011 6238 5295 7")
      assert :vat_uid in Scoring.issuer_hygiene_violations("Acme AG CHE-123.456.789")
      assert :phone in Scoring.issuer_hygiene_violations("Acme AG +41 44 123 45 67")
    end

    test "does not false-positive on clean Swiss, EU, and US merchant names" do
      clean_issuers = [
        "Swisscom (Suisse) SA",
        "Anthropic, PBC",
        "Nous Research Inc.",
        "JUMBO",
        "Hugging Face Inc",
        "Mistral AI SAS",
        "NVIDIA Corporation",
        "Zurich Travel Network (ZVV)",
        "Élhée",
        "CSS Kranken-Versicherung AG",
        "Link, LLC",
        "Hetzner Online GmbH",
        "IKEA AG",
        "Mobility Société Coopérative",
        "Elektrizitätswerk der Stadt Zürich"
      ]

      for issuer <- clean_issuers do
        assert Scoring.issuer_hygiene_violations(issuer) == [],
               "Expected no hygiene violations for #{inspect(issuer)}"
      end
    end

    test "normalizes trailing legal suffixes for loose issuer matching" do
      assert Scoring.normalize_issuer_loose("Anthropic, PBC") ==
               Scoring.normalize_issuer_loose("Anthropic")

      assert Scoring.normalize_issuer_loose("Nous Research Inc.") ==
               Scoring.normalize_issuer_loose("Nous Research")

      assert Scoring.normalize_issuer_loose("Hetzner Online GmbH") ==
               Scoring.normalize_issuer_loose("Hetzner Online")

      refute Scoring.normalize_issuer_loose("Swisscom (Suisse) SA") ==
               Scoring.normalize_issuer_loose("Sunrise")
    end

    test "scores reason_for_payment token F1 and null agreement" do
      assert Scoring.reason_token_f1(nil, nil) == 1.0
      assert Scoring.reason_token_f1("", nil) == 1.0
      assert Scoring.reason_token_f1("Cloud hosting", nil) == 0.0
      assert Scoring.reason_token_f1("Monthly cloud hosting", "Cloud hosting fees") > 0.5
    end
  end

  describe "evaluate_records/2 offline historical baseline" do
    test "scores canonical records, enforces ground-truth hygiene, and strips PII from reports" do
      records = [
        canonical_record(1, "train",
          truth: base_truth("Swisscom (Suisse) SA", 5900),
          prediction: base_truth("Swisscom (Suisse) SA", 5900)
        ),
        canonical_record(2, "validation",
          challenge: true,
          truth: base_truth("Anthropic, PBC", 2000),
          prediction: base_truth("Anthropic, PBC, 548 Market St, 94104 San Francisco", 2000)
        ),
        canonical_record(3, "test",
          truth: base_truth("Mistral AI SAS", 1499, currency: "USD"),
          prediction: base_truth("Mistral AI", 1499, currency: "CHF")
        ),
        # Must be skipped: amended_unclassified has extracted_faithful: nil (never use booked_values)
        %{
          "document_id" => 4,
          "grouping" => %{"split" => "train", "challenge_eval" => false},
          "label" => %{"quality" => "amended_unclassified", "ocr_faithful" => true},
          "ground_truth" => %{
            "extracted_faithful" => nil,
            "booked_values" => base_truth("Booked Only AG", 1000)
          },
          "processing_runs" => [
            %{
              "status" => "success",
              "extraction" => %{"output" => base_truth("Booked Only AG", 1000)}
            }
          ]
        },
        # Must be skipped by default: ocr_faithful: false
        canonical_record(5, "train",
          ocr_faithful: false,
          truth: base_truth("Unfaithful OCR SA", 1000),
          prediction: base_truth("Unfaithful OCR SA", 1000)
        )
      ]

      assert {:ok, report} = ExtractorEval.evaluate_records(records)

      assert report.mode == :offline
      assert report.total_records == 5
      assert report.overall.count == 3
      assert report.skipped == %{missing_ground_truth: 1, ocr_unfaithful: 1}

      # Doc 1: exact 5/5. Doc 2: core 4/4 exact, issuer polluted. Doc 3: currency wrong, issuer loose match.
      assert report.overall.core_4_exact_count == 2
      assert report.overall.core_5_exact_count == 1
      assert report.overall.core_5_clean_count == 1
      assert report.overall.issuer_hygiene_violation_count == 1
      assert report.overall.per_field["currency"].matches == 2
      assert report.overall.per_field["issuer"].exact_matches == 1
      assert report.overall.per_field["issuer"].loose_matches == 2
      assert report.challenge.count == 1
      assert Map.keys(report.by_split) |> Enum.sort() == ["test", "train", "validation"]

      # Neither CLI text nor JSON report may leak financial values or issuer names.
      formatted = ExtractorEval.format_report(report)
      json_text = report |> ExtractorEval.to_json_map() |> Jason.encode!()

      for secret <- [
            "Swisscom",
            "Anthropic",
            "548 Market",
            "Mistral AI",
            "INV-1",
            "Invoice OCR markdown"
          ] do
        refute formatted =~ secret
        refute json_text =~ secret
      end

      assert formatted =~ "## Summary"
      assert formatted =~ "## Per-Field Accuracy"
      assert formatted =~ "postal_address=1"
    end

    test "respects splits, challenge_only, and include_ocr_unfaithful filters" do
      records = [
        canonical_record(1, "train",
          challenge: false,
          truth: base_truth("A SA", 100),
          prediction: base_truth("A SA", 100)
        ),
        canonical_record(2, "validation",
          challenge: true,
          truth: base_truth("B SA", 200),
          prediction: base_truth("B SA", 200)
        ),
        canonical_record(3, "test",
          challenge: true,
          ocr_faithful: false,
          truth: base_truth("C SA", 300),
          prediction: base_truth("C SA", 300)
        )
      ]

      assert {:ok, tv} = ExtractorEval.evaluate_records(records, splits: "train,validation")
      assert tv.overall.count == 2
      assert tv.skipped[:split_filtered] == 1

      assert {:ok, ch} = ExtractorEval.evaluate_records(records, challenge_only: true)
      assert ch.overall.count == 1
      assert ch.skipped[:non_challenge] == 1
      assert ch.skipped[:ocr_unfaithful] == 1

      assert {:ok, inc} =
               ExtractorEval.evaluate_records(records,
                 splits: "test",
                 include_ocr_unfaithful: true
               )

      assert inc.overall.count == 1
    end
  end

  describe "evaluate_records/2 replay mode, save_replay, and compare/2" do
    @tag :tmp_dir
    test "replays with prompt_file, counts failures in denominator, saves replay, and compares improvements/regressions",
         %{tmp_dir: tmp_dir} do
      canonical_path = Path.join(tmp_dir, "canonical.jsonl")
      prompt_path = Path.join(tmp_dir, "candidate_prompt.txt")
      baseline_replay = Path.join(tmp_dir, "baseline.jsonl")
      candidate_replay = Path.join(tmp_dir, "candidate.jsonl")
      output_json = Path.join(tmp_dir, "compare.json")

      File.write!(
        prompt_path,
        "Extract strictly:\nCurrency: {{currency_hint}}\n{{ocr_markdown}}\n"
      )

      records = [
        canonical_record(10, "train",
          truth: base_truth("Swisscom (Suisse) SA", 5900),
          prediction: base_truth("Swisscom (Suisse) SA, 3048 Worblaufen", 5900)
        ),
        canonical_record(11, "validation",
          challenge: true,
          truth: base_truth("Anthropic, PBC", 2000),
          prediction: base_truth("Anthropic, PBC, 94104 San Francisco", 2000)
        ),
        canonical_record(12, "test",
          truth: base_truth("Hetzner Online GmbH", 1428, currency: "EUR"),
          prediction: base_truth("Hetzner Online GmbH", 1428, currency: "EUR")
        )
      ]

      write_jsonl(canonical_path, records)

      # Baseline replay: doc 10 polluted issuer, doc 11 failed extraction, doc 12 clean exact.
      baseline_fun = fn markdown, _hint, _template ->
        cond do
          markdown =~ "doc-10" ->
            {:ok,
             struct!(ExtractedData,
               amount_to_pay_cents: 5900,
               currency: "CHF",
               invoice_date: "2026-09-01",
               invoice_number: "INV-10",
               issuer: "Swisscom (Suisse) SA, 3048 Worblaufen",
               reason_for_payment: "Monthly service"
             ),
             %{
               "extractor_model" => "m1",
               "extractor_backend" => "flm",
               "usage" => %{"input_tokens" => 100, "output_tokens" => 20, "total_cost" => 0.001}
             }}

          markdown =~ "doc-11" ->
            {:error, :missing_structured_output}

          true ->
            {:ok,
             struct!(ExtractedData,
               amount_to_pay_cents: 1428,
               currency: "EUR",
               invoice_date: "2026-09-01",
               invoice_number: "INV-12",
               issuer: "Hetzner Online GmbH",
               reason_for_payment: "Monthly service"
             ),
             %{
               "extractor_model" => "m1",
               "extractor_backend" => "flm",
               "usage" => %{"input_tokens" => 120, "output_tokens" => 25, "total_cost" => 0.002}
             }}
        end
      end

      assert {:ok, base_report} =
               ExtractorEval.evaluate(
                 input: canonical_path,
                 replay: true,
                 eval_fun: baseline_fun,
                 backend: "flm",
                 model: "m1",
                 save_replay: baseline_replay
               )

      assert base_report.mode == :replay
      assert base_report.replay.attempted == 3
      assert base_report.replay.succeeded == 2
      assert base_report.replay.failed == 1
      # Failure stays in denominator: 1/3 exact, not 1/2.
      assert base_report.overall.core_5_exact_count == 1
      assert_in_delta base_report.overall.core_5_exact_rate, 0.3333, 0.001
      assert base_report.overall.error_counts == %{"missing_structured_output" => 1}

      # Refuses to overwrite existing save_replay unless overwrite: true
      assert {:error, {:file_already_exists, ^baseline_replay}} =
               ExtractorEval.evaluate(
                 input: canonical_path,
                 replay: true,
                 eval_fun: baseline_fun,
                 save_replay: baseline_replay
               )

      # Candidate replay: fixes doc 10 & doc 11, regresses doc 12 currency.
      candidate_fun = fn markdown, _hint, template ->
        assert template =~ "Extract strictly:"

        cond do
          markdown =~ "doc-10" ->
            {:ok,
             struct!(ExtractedData,
               amount_to_pay_cents: 5900,
               currency: "CHF",
               invoice_date: "2026-09-01",
               invoice_number: "INV-10",
               issuer: "Swisscom (Suisse) SA",
               reason_for_payment: "Monthly service"
             ),
             %{
               "extractor_model" => "m1",
               "extractor_backend" => "flm",
               "usage" => %{"input_tokens" => 90, "output_tokens" => 18, "total_cost" => 0.001}
             }}

          markdown =~ "doc-11" ->
            {:ok,
             struct!(ExtractedData,
               amount_to_pay_cents: 2000,
               currency: "CHF",
               invoice_date: "2026-09-01",
               invoice_number: "INV-11",
               issuer: "Anthropic, PBC",
               reason_for_payment: "Monthly service"
             ),
             %{
               "extractor_model" => "m1",
               "extractor_backend" => "flm",
               "usage" => %{"input_tokens" => 95, "output_tokens" => 19, "total_cost" => 0.001}
             }}

          true ->
            {:ok,
             struct!(ExtractedData,
               amount_to_pay_cents: 1428,
               currency: "CHF",
               invoice_date: "2026-09-01",
               invoice_number: "INV-12",
               issuer: "Hetzner Online GmbH",
               reason_for_payment: "Monthly service"
             ),
             %{
               "extractor_model" => "m1",
               "extractor_backend" => "flm",
               "usage" => %{"input_tokens" => 100, "output_tokens" => 20, "total_cost" => 0.001}
             }}
        end
      end

      assert {:ok, cand_report} =
               ExtractorEval.evaluate(
                 input: canonical_path,
                 replay: true,
                 prompt_file: prompt_path,
                 eval_fun: candidate_fun,
                 backend: "flm",
                 model: "m1",
                 save_replay: candidate_replay
               )

      assert cand_report.replay.prompt_label == "candidate_prompt.txt"
      assert cand_report.overall.core_5_exact_count == 2
      assert cand_report.overall.issuer_hygiene_violation_count == 0

      # Compare saved replays offline (plus canonical baseline directly!)
      assert {:ok, cmp} =
               ExtractorEval.compare(
                 [
                   "Baseline=#{baseline_replay}",
                   "Candidate=#{candidate_replay}",
                   "Historical=#{canonical_path}"
                 ],
                 output_json: output_json
               )

      assert cmp.shared_count == 3
      assert cmp.baseline == "Baseline"
      cand_delta = Enum.find(cmp.deltas, &(&1.label == "Candidate"))
      assert cand_delta.improved_count == 2
      assert cand_delta.regressed_count == 1
      assert Enum.map(cand_delta.improved_cases, & &1.document_id) == [10, 11]
      assert Enum.map(cand_delta.regressed_cases, & &1.document_id) == [12]
      assert hd(cand_delta.regressed_cases).fields == ["currency"]
      assert cand_delta.delta_hygiene_violations == -1

      formatted = ExtractorEval.format_report(cmp)
      assert formatted =~ "## Leaderboard (Shared Cohort)"
      assert formatted =~ "## Core 5/5 Exact by Split"
      assert formatted =~ "## Deltas vs Baseline"
      assert formatted =~ "Improved docs (Core 5/5): 2 | Regressed docs (Core 5/5): 1"

      decoded = output_json |> File.read!() |> Jason.decode!()
      assert decoded["kind"] == "comparison"
      assert decoded["shared_count"] == 3
      refute Jason.encode!(decoded) =~ "Swisscom"
    end

    @tag :tmp_dir
    test "preflight rejects invalid prompt template variables before calling eval_fun",
         %{tmp_dir: tmp_dir} do
      bad_prompt = Path.join(tmp_dir, "bad_prompt.txt")
      File.write!(bad_prompt, "Hello {{unknown_variable}} {{ocr_markdown}}")

      called = :atomics.new(1, [])

      eval_fun = fn _, _, _ ->
        :atomics.add(called, 1, 1)
        {:error, :should_not_run}
      end

      assert {:error,
              {:invalid_prompt_template, {:missing_prompt_variables, ["unknown_variable"]}}} =
               ExtractorEval.evaluate_records(
                 [
                   canonical_record(1, "train",
                     truth: base_truth("A", 100),
                     prediction: base_truth("A", 100)
                   )
                 ],
                 replay: true,
                 prompt_file: bad_prompt,
                 eval_fun: eval_fun
               )

      assert :atomics.get(called, 1) == 0
    end

    test "compare/2 rejects duplicate labels, duplicate document IDs, disjoint cohorts, and inconsistent truth" do
      row_a = replay_row(1, "train", base_truth("A SA", 100), base_truth("A SA", 100))
      row_b = replay_row(2, "test", base_truth("B SA", 200), base_truth("B SA", 200))
      row_a_diff_split = %{row_a | "split" => "test"}

      assert {:error, :empty_compare_entries} = ExtractorEval.compare([])

      assert {:error, :duplicate_compare_labels} =
               ExtractorEval.compare([
                 %{label: "Dup", records: [row_a]},
                 %{label: "Dup", records: [row_a]}
               ])

      assert {:error, {:invalid_document_ids, "A"}} =
               ExtractorEval.compare([%{label: "A", records: [row_a, row_a]}])

      assert {:error, {:no_common_samples, counts}} =
               ExtractorEval.compare([
                 %{label: "A", records: [row_a]},
                 %{label: "B", records: [row_b]}
               ])

      assert counts["A"].evaluated_count == 1

      assert {:error, :inconsistent_ground_truth} =
               ExtractorEval.compare([
                 %{label: "A", records: [row_a]},
                 %{label: "B", records: [row_a_diff_split]}
               ])
    end
  end

  describe "Mix.Tasks.ZaimuTomo.Dataset.EvalExtractor CLI" do
    @tag :tmp_dir
    test "supports --dump-prompt, --input, and --compare end-to-end", %{tmp_dir: tmp_dir} do
      prompt_out = Path.join(tmp_dir, "default_prompt.txt")
      canonical_path = Path.join(tmp_dir, "canonical.jsonl")
      json_out = Path.join(tmp_dir, "report.json")

      dump_out =
        ExUnit.CaptureIO.capture_io(fn ->
          EvalExtractor.run(["--dump-prompt", prompt_out])
        end)

      assert dump_out =~ "Wrote default extract-invoice prompt template"
      assert File.read!(prompt_out) =~ "{{ocr_markdown}}"

      assert_raise Mix.Error, ~r/refusing to overwrite/, fn ->
        EvalExtractor.run(["--dump-prompt", prompt_out])
      end

      write_jsonl(canonical_path, [
        canonical_record(1, "train",
          truth: base_truth("Swisscom (Suisse) SA", 5900),
          prediction: base_truth("Swisscom (Suisse) SA", 5900)
        )
      ])

      eval_out =
        ExUnit.CaptureIO.capture_io(fn ->
          EvalExtractor.run(["--input", canonical_path, "--output-json", json_out])
        end)

      assert eval_out =~ "Invoice Extractor Eval (offline)"
      assert eval_out =~ "100.0%"
      assert File.exists?(json_out)

      compare_out =
        ExUnit.CaptureIO.capture_io(fn ->
          EvalExtractor.run([
            "--compare",
            "RunA=#{canonical_path}",
            "--compare",
            "RunB=#{canonical_path}"
          ])
        end)

      assert compare_out =~ "Invoice Extractor Comparison"
      assert compare_out =~ "RunA"
      assert compare_out =~ "RunB"
    end
  end

  describe "findings 1-4 regressions" do
    test "finding 1: ordinary VAT words pass Core 5/5, real VAT leaks still fail, and dirty truth is winnable and flagged" do
      for clean_name <- ["VAT Group AG", "Vattenfall AB", "Vatican Library Shop"] do
        fields = %{
          "amount_to_pay_cents" => 1000,
          "currency" => "CHF",
          "invoice_date" => "2026-01-02",
          "invoice_number" => "A-1",
          "issuer" => clean_name,
          "reason_for_payment" => nil
        }

        row = replay_row(1, "train", fields, fields)
        assert {:ok, report} = ExtractorEval.evaluate_records([row])
        assert report.overall.core_5_exact_rate == 1.0
        assert report.overall.issuer_hygiene_by_kind == %{}
      end

      assert :vat_uid in Scoring.issuer_hygiene_violations("Example AG CHE-123.456.789")
      assert :vat_uid in Scoring.issuer_hygiene_violations("Example AG VAT: 123456")

      dirty_truth = %{
        "amount_to_pay_cents" => 1000,
        "currency" => "CHF",
        "invoice_date" => "2026-01-02",
        "invoice_number" => "A-1",
        "issuer" => "Exemplum SA, Rue du Lac 12, 1003 Lausanne",
        "reason_for_payment" => nil
      }

      exact_row = replay_row(2, "train", dirty_truth, dirty_truth)
      assert {:ok, exact_report} = ExtractorEval.evaluate_records([exact_row])
      assert exact_report.overall.core_5_exact_rate == 1.0
      assert exact_report.overall.issuer_hygiene_violation_count == 0
      assert exact_report.overall.truth_hygiene_violation_count == 1
      assert exact_report.overall.truth_hygiene_by_kind == %{"postal_address" => 1}

      formatted = ExtractorEval.format_report(exact_report)
      assert formatted =~ "Ground-truth issuer hygiene notes: 1 (postal_address=1)"
      refute formatted =~ "Exemplum"
      refute formatted =~ "Rue du Lac"

      json = ExtractorEval.to_json_map(exact_report)
      assert json["overall"]["truth_hygiene_violation_count"] == 1
    end

    @tag :tmp_dir
    test "finding 2: preflight rejects a prompt template with typo {ocr_markdown} and makes 0 requests",
         %{tmp_dir: tmp_dir} do
      prompt_path = Path.join(tmp_dir, "typo_prompt.txt")
      File.write!(prompt_path, "Extract invoice fields.\nOCR:\n{ocr_markdown}\n")

      called = :atomics.new(1, [])

      eval_fun = fn _md, _hint, _tpl ->
        :atomics.add(called, 1, 1)
        {:error, :should_not_run}
      end

      records = [
        canonical_record(1, "train",
          truth: base_truth("Exemplum SA", 1000),
          prediction: base_truth("Exemplum SA", 1000)
        )
      ]

      assert {:error, {:invalid_prompt_template, :missing_ocr_markdown_placeholder}} =
               ExtractorEval.evaluate_records(records,
                 replay: true,
                 prompt_file: prompt_path,
                 eval_fun: eval_fun
               )

      assert :atomics.get(called, 1) == 0

      canonical_path = Path.join(tmp_dir, "canonical.jsonl")
      write_jsonl(canonical_path, records)

      assert_raise Mix.Error, ~r/\{\{ocr_markdown\}\}/, fn ->
        EvalExtractor.run([
          "--input",
          canonical_path,
          "--replay",
          "--prompt-file",
          prompt_path,
          "--backend",
          "ollama",
          "--model",
          "extractor"
        ])
      end
    end

    @tag :tmp_dir
    test "finding 3: preflight rejects unwritable --save-replay and --output-json with 0 calls, keeps overwrite guard, and prints report on post-run write failure",
         %{tmp_dir: tmp_dir} do
      regular_file = Path.join(tmp_dir, "not_a_dir")
      File.write!(regular_file, "file")
      existing_dir = Path.join(tmp_dir, "existing_dir")
      File.mkdir_p!(existing_dir)
      existing_replay = Path.join(tmp_dir, "existing_replay.jsonl")
      File.write!(existing_replay, "{}\n")

      called = :atomics.new(1, [])

      eval_fun = fn _md, _hint, _tpl ->
        :atomics.add(called, 1, 1)
        {:error, :should_not_run}
      end

      records = [
        canonical_record(1, "train",
          truth: base_truth("Exemplum SA", 1000),
          prediction: base_truth("Exemplum SA", 1000)
        )
      ]

      # Parent is a file (:enotdir)
      assert {:error, {:unwritable_path, _, :enotdir}} =
               ExtractorEval.evaluate_records(records,
                 replay: true,
                 eval_fun: eval_fun,
                 save_replay: Path.join(regular_file, "out.jsonl")
               )

      # Empty --save-replay ""
      assert {:error, {:invalid_output_path, ""}} =
               ExtractorEval.evaluate_records(records,
                 replay: true,
                 eval_fun: eval_fun,
                 save_replay: ""
               )

      # --save-replay DIR --overwrite
      assert {:error, {:path_is_directory, ^existing_dir}} =
               ExtractorEval.evaluate_records(records,
                 replay: true,
                 overwrite: true,
                 eval_fun: eval_fun,
                 save_replay: existing_dir
               )

      # --output-json DIR
      assert {:error, {:path_is_directory, ^existing_dir}} =
               ExtractorEval.evaluate_records(records,
                 replay: true,
                 eval_fun: eval_fun,
                 output_json: existing_dir
               )

      # Existing replay file without --overwrite still refused with 0 calls
      assert {:error, {:file_already_exists, ^existing_replay}} =
               ExtractorEval.evaluate_records(records,
                 replay: true,
                 eval_fun: eval_fun,
                 save_replay: existing_replay
               )

      assert :atomics.get(called, 1) == 0

      # If a write still fails after the run, report is preserved and CLI prints it anyway.
      midflight_save = Path.join(tmp_dir, "becomes_dir.jsonl")

      midflight_fun = fn _md, _hint, _tpl ->
        File.mkdir_p!(midflight_save)

        {:ok,
         struct!(ExtractedData,
           amount_to_pay_cents: 1000,
           currency: "CHF",
           invoice_date: "2026-09-01",
           invoice_number: "INV-1",
           issuer: "Exemplum SA",
           reason_for_payment: "Monthly service"
         ), %{"extractor_backend" => "flm", "extractor_model" => "m1"}}
      end

      assert {:error, {:post_eval_write_failed, ^midflight_save, :eisdir, preserved_report}} =
               ExtractorEval.evaluate_records(records,
                 replay: true,
                 eval_fun: midflight_fun,
                 save_replay: midflight_save
               )

      assert preserved_report.overall.core_5_exact_count == 1
    end

    @tag :tmp_dir
    test "finding 4: failed replay rows preserve billed usage, cost, and finish_reason without leaking PII",
         %{tmp_dir: tmp_dir} do
      replay_path = Path.join(tmp_dir, "failed_usage.jsonl")

      records = [
        canonical_record(1, "train",
          truth: base_truth("Exemplum Secret AG", 1000),
          prediction: base_truth("Exemplum Secret AG", 1000)
        ),
        canonical_record(2, "train",
          truth: base_truth("Other Secret SA", 2000),
          prediction: base_truth("Other Secret SA", 2000)
        ),
        canonical_record(3, "train",
          truth: base_truth("Third Secret GmbH", 3000),
          prediction: base_truth("Third Secret GmbH", 3000)
        )
      ]

      eval_fun = fn md, _hint, _tpl ->
        cond do
          md =~ "doc-1" ->
            {:error, :missing_structured_output,
             %{
               "extractor_backend" => "nousresearch",
               "extractor_model" => "qwen/qwen4-35b-a3b",
               "usage" => %{
                 "input_tokens" => 1000,
                 "output_tokens" => 8192,
                 "total_cost" => 0.015
               },
               "finish_reason" => "length"
             }}

          md =~ "doc-2" ->
            {:error, {:validation_failed, %{currency: ["must be a supported ISO 4217 code"]}},
             %{
               "extractor_backend" => "nousresearch",
               "extractor_model" => "qwen/qwen4-35b-a3b",
               "usage" => %{"input_tokens" => 500, "output_tokens" => 50, "total_cost" => 0.002},
               "finish_reason" => "stop"
             }}

          true ->
            {:error, {:llm_request_failed, %{status: 400, reason: "bad request"}}}
        end
      end

      assert {:ok, report} =
               ExtractorEval.evaluate_records(records,
                 replay: true,
                 eval_fun: eval_fun,
                 save_replay: replay_path
               )

      assert report.overall.failed == 3
      assert report.overall.core_5_exact_rate == 0.0
      assert report.operational.total_input_tokens == 1500
      assert report.operational.total_output_tokens == 8242
      assert_in_delta report.operational.total_cost, 0.017, 1.0e-6

      saved_rows =
        replay_path
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      [row1, row2, row3] = saved_rows

      assert row1["meta"]["usage"] == %{
               "input_tokens" => 1000,
               "output_tokens" => 8192,
               "total_cost" => 0.015
             }

      assert row1["meta"]["finish_reason"] == "length"

      assert row2["meta"]["usage"] == %{
               "input_tokens" => 500,
               "output_tokens" => 50,
               "total_cost" => 0.002
             }

      assert row2["meta"]["finish_reason"] == "stop"
      assert row3["meta"]["usage"] == nil
      assert row3["meta"]["finish_reason"] == nil

      formatted = ExtractorEval.format_report(report)
      assert formatted =~ "in=1500"
      assert formatted =~ "out=8242"
      assert formatted =~ "$0.0170"
      assert formatted =~ "finish_reason=length"

      for secret <- ["Exemplum Secret", "Other Secret", "Third Secret", "Invoice OCR markdown"] do
        refute formatted =~ secret
        refute report |> ExtractorEval.to_json_map() |> Jason.encode!() =~ secret
      end
    end
  end

  defp base_truth(issuer, amount_cents, opts \\ []) do
    %{
      "amount_to_pay_cents" => amount_cents,
      "currency" => Keyword.get(opts, :currency, "CHF"),
      "invoice_date" => Keyword.get(opts, :invoice_date, "2026-09-01"),
      "invoice_number" => Keyword.get(opts, :invoice_number, "INV-1"),
      "issuer" => issuer,
      "reason_for_payment" => Keyword.get(opts, :reason_for_payment, "Monthly service")
    }
  end

  defp canonical_record(doc_id, split, opts) do
    truth = Keyword.fetch!(opts, :truth) |> Map.put("invoice_number", "INV-#{doc_id}")
    prediction = Keyword.fetch!(opts, :prediction) |> Map.put("invoice_number", "INV-#{doc_id}")

    %{
      "dataset_schema_version" => 1,
      "document_id" => doc_id,
      "inputs" => %{
        "currency_hint" => "CHF",
        "ocr" => %{"markdown" => "Invoice OCR markdown for doc-#{doc_id}"}
      },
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
      "grouping" => %{
        "split" => split,
        "challenge_eval" => Keyword.get(opts, :challenge, false)
      },
      "processing_runs" => [
        %{
          "status" => "success",
          "extraction" => %{
            "model" => "qwen/qwen4-35b-a3b",
            "backend" => "nousresearch",
            "prompt_name" => "extract-invoice",
            "prompt_version" => 3,
            "latency_s" => 1.2,
            "output" => prediction,
            "usage" => %{"input_tokens" => 500, "output_tokens" => 60},
            "cost" => 0.0005
          }
        }
      ]
    }
  end

  defp replay_row(doc_id, split, truth, pred) do
    %{
      "record_type" => "extractor_eval_v1",
      "document_id" => doc_id,
      "split" => split,
      "challenge_eval" => false,
      "ocr_faithful" => true,
      "ground_truth" => truth,
      "prediction" => pred,
      "status" => "ok",
      "error" => nil,
      "meta" => %{"latency_ms" => 50}
    }
  end

  defp write_jsonl(path, rows) do
    File.write!(path, Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n")
  end
end
