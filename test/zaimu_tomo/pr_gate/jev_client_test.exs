defmodule ZaimuTomo.PrGate.JevClientTest do
  use ExUnit.Case, async: true

  alias ZaimuTomo.PrGate.{BlastRadius, JevClient}

  @req_stub __MODULE__

  test "sends valid System One request over ReqLLM.evaluate/4 and parses score, noul, and choice answers" do
    Req.Test.stub(@req_stub, fn conn ->
      assert {conn.method, conn.request_path} == {"POST", "/v1/systemone"}
      body = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert body["model"] == "jev-latest" and body["state"]["title"] == "fix: badge"
      assert body["state"]["metrics"]["prod_lines_changed"] == 8

      q = body["questions"]

      assert Enum.sort(Map.keys(q)) ==
               ~w(blast_radius hidden_risk intent_mismatch recommended_gate test_integrity_risk)

      assert q["blast_radius"]["type"] == "score" and length(q["blast_radius"]["criteria"]) == 4
      assert q["hidden_risk"]["type"] == "noul" and q["test_integrity_risk"]["type"] == "noul"
      assert q["intent_mismatch"]["type"] == "noul" and q["recommended_gate"]["type"] == "choice"

      Req.Test.json(conn, %{
        "model" => "jev-1.14.0",
        "answers" => %{
          "blast_radius" => %{
            "type" => "score",
            "score" => 0.35,
            "confidence" => 0.91,
            "probabilities" => %{"0" => 0.70, "1" => 0.25, "2" => 0.05, "3" => 0.0}
          },
          "hidden_risk" => %{"type" => "noul", "noul" => 0.04},
          "test_integrity_risk" => %{"type" => "noul", "noul" => 0.02},
          "intent_mismatch" => %{"type" => "noul", "noul" => 0.03},
          "recommended_gate" => %{
            "type" => "choice",
            "choice" => "auto_merge",
            "confidence" => 0.94,
            "probabilities" => %{
              "auto_merge" => 0.94,
              "ai_rubric_review" => 0.05,
              "human_review" => 0.01
            }
          }
        },
        "usage" => %{"input_tokens" => 620, "output_tokens" => 24}
      })
    end)

    pr_in = %{
      title: "fix: badge",
      body: "Adjusts SpendingLive.",
      files: [
        %{path: "lib/zaimu_tomo_web/live/spending_live/index.ex", additions: 5, deletions: 3}
      ],
      diff_body: "- old()\n+ new()"
    }

    assert {:ok, jev} =
             JevClient.evaluate(pr_in, BlastRadius.analyze(pr_in),
               api_key: "test-key",
               base_url: "https://api.typesafe.test",
               model: "jev-latest",
               req_http_options: [plug: {Req.Test, @req_stub}, retry: false]
             )

    assert jev.model == "jev-1.14.0" and jev.blast_radius.score == 0.35 and
             jev.blast_radius.confidence == 0.91

    assert_in_delta jev.blast_radius.normalized_score, 0.35 / 3.0, 0.0001
    assert {jev.hidden_risk, jev.test_integrity_risk, jev.intent_mismatch} == {0.04, 0.02, 0.03}

    assert jev.recommended_gate.choice == "auto_merge" and
             jev.recommended_gate.probabilities["human_review"] == 0.01

    assert {jev.usage.input_tokens, jev.usage.output_tokens} == {620, 24}
  end

  test "honors pinned model IDs and rejects errors inside successful responses" do
    evaluator = fn model, _, _, _ ->
      assert %{provider: :typesafe, id: "jev-99.0.1"} = model

      {:ok,
       %ReqLLM.Response{
         id: "failed",
         model: "jev-99.0.1",
         context: ReqLLM.Context.new(),
         error: :timeout
       }}
    end

    assert {:error, :timeout} = eval_tiny(model: "jev-99.0.1", evaluator: evaluator)
  end

  test "returns :missing_api_key when api_key is absent" do
    for key <- [nil, ""], do: assert({:error, :missing_api_key} == eval_tiny(api_key: key))
  end

  test "rejects malformed Jev responses or out-of-range probabilities" do
    bad_obj = %{
      "blast_radius" => %{
        "type" => "score",
        "score" => 5.0,
        "confidence" => 0.9,
        "probabilities" => %{"0" => 1.0}
      }
    }

    bad_eval = fn _, _, _, _ ->
      {:ok,
       %ReqLLM.Response{
         id: "bad",
         model: "jev-1.14.0",
         context: ReqLLM.Context.new(),
         object: bad_obj,
         usage: %{}
       }}
    end

    assert {:error, :invalid_response} = eval_tiny(evaluator: bad_eval)
  end

  test "classifies HTTP errors, timeouts, and transport failures cleanly without leaking payloads" do
    cases = [
      {struct(ReqLLM.Error.API.Timeout, kind: :total, timeout: 500), :timeout},
      {struct(ReqLLM.Error.API.Request, status: 429, response_body: %{"secret" => "x"}),
       {:http, 429}},
      {struct(ReqLLM.Error.API.Request, cause: struct(ReqLLM.Error.API.Response, status: 401)),
       {:http, 401}},
      {struct(ReqLLM.Error.API.Request, cause: %Req.TransportError{reason: :econnrefused}),
       :transport}
    ]

    for {err, exp} <- cases,
        do: assert({:error, ^exp} = eval_tiny(evaluator: fn _, _, _, _ -> {:error, err} end))
  end

  test "assembles bounded fallback diff from file patches, summarizes mix.lock, and emits completeness metrics" do
    mix_patch = "@@ -1 +1 @@\n- {:req_llm, \"~> 1.30\"}\n+ {:req_llm, \"~> 1.31\"}"

    lock_patch =
      ~s(-  "req_llm": {:hex, :req_llm, "1.30.0", "a", [:mix], [], "hexpm", "b"},\n+  "req_llm": {:hex, :req_llm, "1.31.0", "c", [:mix], [], "hexpm", "d"},)

    pr_in = %{
      title: "deps: bump",
      body: "Routine",
      files: [
        %{path: "mix.exs", additions: 1, deletions: 1, patch: mix_patch},
        %{path: "mix.lock", additions: 1, deletions: 1, patch: lock_patch},
        %{path: "assets/package-lock.json", additions: 10, deletions: 10, patch: "ignored"}
      ]
    }

    state = JevClient.build_state(pr_in, BlastRadius.analyze(pr_in))

    assert state["diff"] =~ "--- mix.exs" and
             state["diff"] =~ "--- mix.lock (summarized package version deltas)"

    assert state["diff"] =~ "  req_llm: 1.30.0 -> 1.31.0 (minor)"
    assert state["diff"] =~ "[TRUNCATED: omitted/clipped files: assets/package-lock.json]"
    refute state["diff"] =~ "ignored"
    assert not state["metrics"]["diff_complete"] and state["metrics"]["diff_truncated"]
    assert state["metrics"]["diff_omitted_files"] == ["assets/package-lock.json"]
  end

  test "build_state preserves truncation markers when over-budget diff_body is supplied" do
    pr_in = %{
      title: "refactor",
      body: "Cleanup",
      diff_body: String.duplicate("a", 35_000),
      files: [
        %{path: "lib/zaimu_tomo_web/live/spending_live/index.ex", additions: 500, deletions: 100}
      ]
    }

    facts = BlastRadius.analyze(pr_in)
    state = JevClient.build_state(pr_in, facts)
    assert not facts.diff_complete? and facts.diff_truncated?
    assert String.length(state["diff"]) <= 32_000 and state["diff"] =~ "[TRUNCATED:"
    assert not state["metrics"]["diff_complete"] and state["metrics"]["diff_truncated"]
  end

  test "deserialize_assessment/1 validates and rehydrates JSON maps into atom-keyed structs" do
    br = %{
      "score" => 0.9,
      "confidence" => 0.85,
      "probabilities" => %{"0" => 0.4, "1" => 0.5, "2" => 0.1, "3" => 0.0}
    }

    gate_p = %{"auto_merge" => 0.2, "ai_rubric_review" => 0.72, "human_review" => 0.08}

    json = %{
      "model" => "jev-1.14.0",
      "usage" => %{"input_tokens" => 500, "output_tokens" => 120, "total_tokens" => 620},
      "blast_radius" => br,
      "hidden_risk" => 0.12,
      "test_integrity_risk" => 0.04,
      "intent_mismatch" => 0.05,
      "recommended_gate" => %{
        "choice" => "ai_rubric_review",
        "confidence" => 0.72,
        "probabilities" => gate_p
      }
    }

    assert {:ok, jev} = JevClient.deserialize_assessment(json)

    assert jev.model == "jev-1.14.0" and jev.usage.total_tokens == 620 and
             jev.blast_radius.score == 0.9

    assert_in_delta jev.blast_radius.normalized_score, 0.3, 0.0001
    assert jev.recommended_gate.choice == "ai_rubric_review"
    assert {:error, :invalid_response} = JevClient.deserialize_assessment(%{"hidden_risk" => 2.0})
    assert {:error, :invalid_response} = JevClient.deserialize_assessment(nil)
  end

  defp eval_tiny(opts) do
    pr = %{title: "tiny", files: []}
    JevClient.evaluate(pr, BlastRadius.analyze(pr), Keyword.put_new(opts, :api_key, "test-key"))
  end
end
