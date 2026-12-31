defmodule ZaimuTomo.Datasets.ExtractorEvalInvariantsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Mix.Tasks.ZaimuTomo.Dataset.EvalExtractor, as: EvalTask
  alias ZaimuTomo.Datasets.ExtractorEval
  alias ZaimuTomo.Datasets.ExtractorEval.Scoring
  alias ZaimuTomo.Datasets.Splits
  alias ZaimuTomo.LLMClient

  describe "CLI help, @moduledoc, and option schema zero-drift invariants" do
    test "@moduledoc and --help / -h output are identical to help_text/0" do
      {:docs_v1, _, _, _, %{"en" => moduledoc}, _, _} = Code.fetch_docs(EvalTask)
      expected = EvalTask.help_text()
      assert moduledoc == expected

      for flag <- ["--help", "-h"] do
        output = capture_io(fn -> EvalTask.run([flag]) end)
        assert String.trim_trailing(output) == expected
      end
    end

    test "every CLI switch is documented and every --flag in help_text/0 exists in option_specs/0" do
      help = EvalTask.help_text()
      flags = MapSet.new(EvalTask.option_specs(), fn {key, _, _, _} -> key_to_flag(key) end)

      for flag <- flags, do: assert(help =~ flag)

      for [flag] <- Regex.scan(~r/(?<![\w-])--[a-z][a-z0-9-]*/, help) do
        assert flag in flags
      end

      for {short, key} <- EvalTask.option_aliases() do
        assert key_to_flag(key) in flags
        assert help =~ "-#{short}"
      end
    end

    test "help_text/0 reflects live runtime constants and modules share split definitions" do
      help = EvalTask.help_text()
      assert ExtractorEval.valid_splits() == Scoring.split_order()

      for backend <- LLMClient.backends(), do: assert(help =~ Atom.to_string(backend))
      for split <- ExtractorEval.valid_splits(), do: assert(help =~ split)
      assert help =~ "1..#{ExtractorEval.max_concurrency()}"
      assert help =~ "default: #{ExtractorEval.default_concurrency()}"
      assert help =~ "1..#{ExtractorEval.max_runs()}"
      assert help =~ "default: #{ExtractorEval.default_runs()}"
      assert help =~ "default: #{ExtractorEval.default_case_limit()}"
    end

    test "invalid or empty CLI arguments fail fast with a pointer to --help" do
      for args <- [[], ["--not-a-real-flag"]] do
        err = assert_raise Mix.Error, fn -> EvalTask.run(args) end
        assert err.message =~ "--help"
      end
    end
  end

  defp key_to_flag(key), do: "--" <> String.replace(Atom.to_string(key), "_", "-")

  describe "AST purity, offline boundary, and production-parity invariants" do
    test "Scoring and Formatter remain pure with no DB, filesystem, network, or Logger calls" do
      for file <- ~w(scoring formatter) do
        path = "zaimu_tomo/datasets/extractor_eval/#{file}.ex"
        violations = check_pure_source(read_source(path))
        assert violations == [], "#{path} violated purity: #{inspect(violations)}"
      end
    end

    test "ExtractorEval and Mix task never touch Repo, Oban, Storage, Web, or networked Langfuse" do
      for path <-
            ~w(zaimu_tomo/datasets/extractor_eval.ex mix/tasks/zaimu_tomo.dataset.eval_extractor.ex) do
        violations = check_harness_source(read_source(path))
        assert violations == [], "#{path} violated offline boundary: #{inspect(violations)}"
      end
    end

    test "LLMClient eval path shares @invoice_schema with production and never calls Langfuse network or OTel spans" do
      assert check_llm_eval_source(read_source("zaimu_tomo/llm_client.ex")) == []
    end

    test "AST checkers catch deliberate purity, offline-boundary, and parity violations" do
      pure =
        check_pure_source("""
        defmodule ZaimuTomo.Datasets.ExtractorEval.BadPure do
          alias ZaimuTomo.Repo, as: DB
          def leak, do: {DB.all([]), File.read!("x")}
        end
        """)

      assert {:impure_module, [:ZaimuTomo, :Repo]} in pure
      assert {:impure_module, [:File]} in pure

      harness =
        check_harness_source("""
        defmodule ZaimuTomo.Datasets.BadHarness do
          alias ZaimuTomo.{Langfuse, Repo}
          def run, do: {Repo.all([]), Langfuse.fetch_prompt("extract-invoice")}
        end
        """)

      assert {:forbidden_module, [:ZaimuTomo, :Repo]} in harness
      assert {:networked_langfuse, :fetch_prompt} in harness

      llm =
        check_llm_eval_source("""
        defmodule ZaimuTomo.BadLLMClient do
          alias ZaimuTomo.Langfuse
          def extract_invoice_with_meta(md, hint), do: {@invoice_schema, md, hint}
          def render_eval_prompt(_md, _hint, _opts), do: Langfuse.fetch_prompt("extract-invoice")
          def run_eval_extraction(_resolved, _prompt), do: {span_llm("oops"), @other_schema}
        end
        """)

      assert {:eval_networked_langfuse, :fetch_prompt} in llm
      assert {:eval_otel_span, :span_llm} in llm
      assert {:missing_invoice_schema, :run_eval_extraction} in llm
    end
  end

  @forbidden [
    [:ZaimuTomo, :Repo],
    [:Ecto, :Repo],
    [:Oban],
    [:ZaimuTomo, :Storage],
    [:ZaimuTomoWeb],
    [:Phoenix, :PubSub]
  ]
  @impure @forbidden ++
            [
              [:File],
              [:System],
              [:Req],
              [:ReqLLM],
              [:ZaimuTomo, :LLMClient],
              [:ZaimuTomo, :Langfuse],
              [:Application],
              [:Logger]
            ]
  @networked ~w(fetch_prompt trace_document_processing trace_statement_extraction
                trace_llm_generation trace_span create_user_score)a
  @eval_funs ~w(extract_invoice_for_eval resolve_eval_config fetch_or_resolve_eval_config
                render_eval_prompt run_eval_extraction)a

  defp read_source(path), do: File.read!(Path.expand("../../../lib/#{path}", __DIR__))

  defp check_pure_source(source) do
    ast = Code.string_to_quoted!(source)
    for mod <- module_refs(ast, aliases(ast)), mod in @impure, do: {:impure_module, mod}
  end

  defp check_harness_source(source) do
    ast = Code.string_to_quoted!(source)
    aliases = aliases(ast)

    modules =
      for mod <- module_refs(ast, aliases), mod in @forbidden, do: {:forbidden_module, mod}

    network =
      for {[:ZaimuTomo, :Langfuse], fun} <- remote_calls(ast, aliases),
          fun in @networked,
          do: {:networked_langfuse, fun}

    modules ++ network
  end

  defp check_llm_eval_source(source) do
    ast = Code.string_to_quoted!(source)
    aliases = aliases(ast)

    functions =
      for {kind, _, [head, body]} <- Macro.prewalker(ast),
          kind in [:def, :defp],
          do: {function_name(head), body}

    bodies = for {name, body} <- functions, name in @eval_funs, do: body
    violations = Enum.flat_map(Enum.reverse(bodies), &eval_violations(&1, aliases))

    schema_users =
      for {name, body} <- functions,
          {:@, _, [{:invoice_schema, _, nil}]} <- Macro.prewalker(body),
          do: name

    missing = [:extract_invoice_with_meta, :run_eval_extraction] -- schema_users
    Enum.uniq(violations) ++ Enum.map(missing, &{:missing_invoice_schema, &1})
  end

  defp eval_violations(body, aliases) do
    remote =
      Enum.flat_map(remote_calls(body, aliases), fn
        {[:ZaimuTomo, :Langfuse], fun} when fun in @networked -> [{:eval_networked_langfuse, fun}]
        {mod, _} when mod in @forbidden -> [{:eval_forbidden_module, mod}]
        _ -> []
      end)

    spans =
      for {:span_llm, _, args} <- Macro.prewalker(body),
          is_list(args),
          do: {:eval_otel_span, :span_llm}

    remote ++ spans
  end

  defp function_name({:when, _, [head | _]}), do: function_name(head)
  defp function_name({name, _, _}) when is_atom(name), do: name
  defp function_name(_), do: nil

  defp aliases(ast) do
    for {:alias, _, args} <- Macro.prewalker(ast), pair <- alias_pairs(args), into: %{}, do: pair
  end

  defp alias_pairs([{:__aliases__, _, parts}]), do: [{List.last(parts), parts}]

  defp alias_pairs([{:__aliases__, _, parts}, [as: {:__aliases__, _, [name]}]]),
    do: [{name, parts}]

  defp alias_pairs([{{:., _, [{:__aliases__, _, prefix}, :{}]}, _, children}]) do
    for {:__aliases__, _, tail} <- children, do: {List.last(tail), prefix ++ tail}
  end

  defp alias_pairs(_), do: []

  defp module_refs(ast, aliases) do
    # Declarations alone aren't uses. Keep the module bodies for traversal.
    {_, refs} =
      Macro.prewalk(ast, [], fn
        {:alias, _, _}, acc -> {nil, acc}
        {:defmodule, _, [{:__aliases__, _, _}, [do: body]]}, acc -> {body, acc}
        {:__aliases__, _, parts} = node, acc -> {node, [expand_alias(parts, aliases) | acc]}
        node, acc -> {node, acc}
      end)

    Enum.uniq(refs)
  end

  defp remote_calls(ast, aliases) do
    calls =
      for {{:., _, [{:__aliases__, _, parts}, fun]}, _, _} <- Macro.prewalker(ast),
          is_atom(fun),
          do: {expand_alias(parts, aliases), fun}

    calls |> Enum.reverse() |> Enum.uniq()
  end

  defp expand_alias([head | rest], aliases), do: Map.get(aliases, head, [head]) ++ rest

  @truth %{
    amount_to_pay_cents: 4200,
    currency: "CHF",
    invoice_date: "2026-01-15",
    issuer: "SENTINEL_TRUTH_ISSUER_4412",
    invoice_number: "SENTINEL_TRUTH_INVNUM_7721",
    reason_for_payment: "SENTINEL_TRUTH_REASON_3309"
  }
  @prediction %{
    @truth
    | issuer: "SENTINEL_PRED_ISSUER_6610",
      invoice_number: "SENTINEL_PRED_INVNUM_5518",
      reason_for_payment: "SENTINEL_PRED_REASON_8824"
  }

  test "no sensitive fields, prompt text, or exception messages leak into reports, JSON, or logs" do
    records = canary_records([102])
    {:ok, offline} = ExtractorEval.evaluate_records(records)
    assert offline.overall.count == 3
    assert_no_sentinels(offline)

    opts = [
      replay: true,
      prompt_template: "SENTINEL_PROMPT_SECRET_2193 {{currency_hint}} {{ocr_markdown}}",
      eval_fun: &replay_canary/3,
      concurrency: 1
    ]

    {{:ok, replay}, logs} = with_log(fn -> ExtractorEval.evaluate_records(records, opts) end)
    assert replay.overall.count == 3
    assert replay.overall.failed == 2
    assert_no_sentinels(replay, logs)

    {:ok, flips} = Agent.start_link(fn -> 0 end)
    on_exit(fn -> if Process.alive?(flips), do: Agent.stop(flips) end)

    flaky_fun = fn markdown, hint, prompt ->
      n = Agent.get_and_update(flips, &{&1 + 1, &1 + 1})

      if String.contains?(markdown, "DOC_103") and rem(n, 2) == 0,
        do: {:ok, stringify_keys(@truth), %{"finish_reason" => "stop"}},
        else: replay_canary(markdown, hint, prompt)
    end

    multi_opts = Keyword.merge(opts, runs: 2, eval_fun: flaky_fun)

    {{:ok, multi}, multi_logs} =
      with_log(fn -> ExtractorEval.evaluate_records(records, multi_opts) end)

    assert multi.stability.runs == 2
    assert multi.stability.flaky_count == 1
    assert_no_sentinels(multi, multi_logs)

    {:ok, comparison} =
      ExtractorEval.compare([
        %{label: "Baseline", records: records},
        %{label: "Candidate", records: canary_records([101, 103])}
      ])

    assert comparison.shared_count == 3
    assert_no_sentinels(comparison)
  end

  defp assert_no_sentinels(report, logs \\ "") do
    text = ExtractorEval.format_report(report)
    json = Jason.encode!(ExtractorEval.to_json_map(report))
    # Check the shared prefix to catch truncated values too.
    for output <- [text, json, logs], do: refute(output =~ "SENTINEL_", "PII sentinel leaked")
  end

  defp replay_canary("DOC_101" <> _, _, _),
    do: {:error, {:http_error, 422, "SENTINEL_HTTP_ERR_BODY_9045"}}

  defp replay_canary("DOC_102" <> _, _, _), do: raise("SENTINEL_RAISED_BOOM_1182")

  defp replay_canary(_, _, _) do
    usage = %{"input_tokens" => 10, "output_tokens" => 5}
    {:ok, stringify_keys(@prediction), %{"usage" => usage, "finish_reason" => "stop"}}
  end

  defp canary_records(matching_ids) do
    match = %{@truth | reason_for_payment: @prediction.reason_for_payment}

    for {id, split} <- [{101, "train"}, {102, "validation"}, {103, "test"}] do
      fields = if id in matching_ids, do: match, else: @prediction
      run = %{"status" => "success", "extraction" => %{"output" => stringify_keys(fields)}}
      ocr = %{"markdown" => "DOC_#{id} SENTINEL_OCR_RAW_BODY_9817"}

      %{
        "document_id" => id,
        "grouping" => %{"split" => split, "challenge_eval" => true},
        "label" => %{"ocr_faithful" => true, "quality" => "gold_reviewed"},
        "inputs" => %{"currency_hint" => "CHF", "ocr" => ocr},
        "ground_truth" => %{"extracted_faithful" => stringify_keys(@truth)},
        "processing_runs" => [run]
      }
    end
  end

  defp stringify_keys(fields),
    do: Map.new(fields, fn {key, value} -> {Atom.to_string(key), value} end)

  @valid_fields %{
    "amount_to_pay_cents" => 1000,
    "currency" => "CHF",
    "invoice_date" => "2026-01-02",
    "invoice_number" => "INV-1",
    "issuer" => "Acme AG",
    "reason_for_payment" => "Monthly subscription"
  }

  describe "Scoring mathematical and totality properties" do
    test "a successful response with an empty prediction misses every populated core field" do
      score = Scoring.score_sample(sample(1, "train", %{}))
      assert score.status == "ok"

      assert score.mismatched_fields ==
               ~w(amount_to_pay_cents currency invoice_date invoice_number issuer)

      assert score.hygiene_violations == []
      refute score.core_5_clean
    end

    test "every declared hygiene kind has a positive trigger" do
      examples = %{
        multiline: "Example AG\nLine 2",
        email: "Example AG billing@example.ch",
        iban: "Example AG CH93 0076 2011 6238 5295 7",
        vat_uid: "Example AG CHE-123.456.789",
        phone: "Example AG +41 44 123 45 67",
        postal_address: "Example AG, CH-8001 Zürich"
      }

      for kind <- Scoring.hygiene_kinds() do
        assert kind in Scoring.issuer_hygiene_violations(Map.fetch!(examples, kind))
      end
    end

    property "issuer_hygiene_violations/1 is total and returns sorted unique declared atoms" do
      check all(input <- optional_text(80)) do
        violations = Scoring.issuer_hygiene_violations(input)
        assert is_list(violations)
        assert violations == Enum.sort(Enum.uniq(violations))
        assert Enum.all?(violations, &(&1 in Scoring.hygiene_kinds()))
      end
    end

    property "normalize_issuer_loose/1 is total, idempotent, and implied by exact normalization" do
      issuer = string(:printable, max_length: 40)

      check all(a <- issuer, b <- issuer) do
        loose = Scoring.normalize_issuer_loose(a)
        assert Scoring.normalize_issuer_loose(loose) == loose

        if Splits.normalize_issuer(a) == Splits.normalize_issuer(b) do
          assert loose == Scoring.normalize_issuer_loose(b)
        end
      end
    end

    property "reason_token_f1/2 is total, bounded in 0.0..1.0, symmetric, and reflexive" do
      check all(a <- optional_text(60), b <- optional_text(60)) do
        score = Scoring.reason_token_f1(a, b)
        assert score >= 0.0 and score <= 1.0
        assert_in_delta score, Scoring.reason_token_f1(b, a), 1.0e-12
        assert_in_delta Scoring.reason_token_f1(a, a), 1.0, 1.0e-12
      end
    end

    property "score_sample/1 is deterministic and failed rows never inflate accuracy denominators" do
      check all(samples <- list_of(sample_generator(), min_length: 1, max_length: 12)) do
        scored = Enum.map(samples, &Scoring.score_sample/1)
        assert scored == Enum.map(samples, &Scoring.score_sample/1)

        overall = Scoring.summarize(scored).overall
        assert overall.count == length(samples)
        assert overall.count == overall.succeeded + overall.failed
        assert overall.core_5_exact_count <= overall.core_5_clean_count
        assert overall.core_5_clean_count <= overall.core_4_exact_count
        assert overall.core_4_exact_count <= overall.succeeded

        failure = Scoring.score_sample(sample(999_999, "test", nil))
        after_failure = Scoring.summarize(scored ++ [failure]).overall
        assert after_failure.count == overall.count + 1
        assert after_failure.failed == overall.failed + 1

        for rate <- [:core_4_exact_rate, :core_5_exact_rate, :core_5_clean_rate] do
          assert Map.fetch!(after_failure, rate) <= Map.fetch!(overall, rate) + 1.0e-12
        end

        for field <- Scoring.strict_fields() do
          assert after_failure.per_field[field].accuracy <=
                   overall.per_field[field].accuracy + 1.0e-12
        end
      end
    end

    property "summarize_runs/2 maintains pass^N <= mean <= pass@N, min <= mean <= max, and flaky accounting" do
      check all(
              runs <- integer(2..4),
              doc_count <- integer(1..6),
              outcomes <- list_of(boolean(), length: runs * doc_count)
            ) do
        samples =
          for {pass?, idx} <- Enum.with_index(outcomes) do
            run = div(idx, doc_count) + 1
            doc_id = rem(idx, doc_count) + 1
            pred = if pass?, do: @valid_fields, else: %{@valid_fields | "issuer" => "Other"}

            sample(doc_id, "train", pred)
            |> Map.put("run", run)
            |> Scoring.score_sample()
          end

        s = Scoring.summarize_runs(samples)
        r = s.core_5_exact

        assert s.runs == runs
        assert s.docs_per_run == doc_count
        assert r.min <= r.mean + 1.0e-4
        assert r.mean <= r.max + 1.0e-4
        assert_in_delta r.spread, r.max - r.min, 1.0e-4
        assert s.pass_all_core_5_rate <= r.mean + 1.0e-4
        assert r.mean <= s.pass_any_core_5_rate + 1.0e-4
        assert s.flaky_count == s.pass_any_core_5_count - s.pass_all_core_5_count
        assert length(s.flaky_cases) == s.flaky_count

        # Identical runs must report zero spread and zero flaky docs.
        first_run = Enum.filter(samples, &(&1.run == 1))
        repeated = for r_no <- 1..runs, row <- first_run, do: %{row | run: r_no}
        stable = Scoring.summarize_runs(repeated)
        assert stable.core_5_exact.spread == 0.0
        assert stable.flaky_count == 0
        assert stable.pass_all_core_5_count == stable.pass_any_core_5_count
      end
    end
  end

  defp optional_text(limit), do: one_of([constant(nil), string(:printable, max_length: limit)])

  defp sample_generator do
    gen all(
          id <- integer(1..10_000),
          split <- member_of(Scoring.split_order()),
          status <- member_of(["ok", "ok", "error"]),
          exact? <- boolean(),
          hygiene_leak? <- boolean()
        ) do
      prediction = if status == "ok", do: prediction(exact?, hygiene_leak?)
      Map.put(sample(id, split, prediction), "challenge_eval", false)
    end
  end

  defp prediction(exact?, hygiene_leak?) do
    fields =
      if exact?,
        do: @valid_fields,
        else: %{@valid_fields | "issuer" => "Acme", "amount_to_pay_cents" => 999}

    if hygiene_leak?, do: %{fields | "issuer" => "Acme AG billing@acme.ch"}, else: fields
  end

  defp sample(id, split, prediction) do
    %{
      "document_id" => id,
      "split" => split,
      "status" => if(prediction, do: "ok", else: "error"),
      "error" => if(prediction, do: nil, else: "timeout"),
      "ground_truth" => @valid_fields,
      "prediction" => prediction
    }
  end
end
