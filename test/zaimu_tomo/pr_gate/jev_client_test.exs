defmodule ZaimuTomo.PrGate.JevClientTest do
  use ExUnit.Case, async: true

  alias ZaimuTomo.PrGate.BlastRadius
  alias ZaimuTomo.PrGate.JevClient

  @req_stub __MODULE__

  test "sends valid System One request over ReqLLM.evaluate/4 and parses score, noul, and choice answers" do
    Req.Test.stub(@req_stub, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/v1/systemone"

      body = conn |> Req.Test.raw_body() |> Jason.decode!()
      assert body["model"] == "jev-latest"
      assert body["state"]["title"] == "fix: format amount badge on spending page"
      assert body["state"]["metrics"]["prod_lines_changed"] == 8

      assert Enum.sort(Map.keys(body["questions"])) ==
               ~w(blast_radius hidden_risk intent_mismatch recommended_gate test_integrity_risk)

      assert body["questions"]["blast_radius"]["type"] == "score"
      assert length(body["questions"]["blast_radius"]["criteria"]) == 4
      assert body["questions"]["hidden_risk"]["type"] == "noul"
      assert body["questions"]["test_integrity_risk"]["type"] == "noul"
      assert body["questions"]["intent_mismatch"]["type"] == "noul"
      assert body["questions"]["recommended_gate"]["type"] == "choice"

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

    pr_input = %{
      title: "fix: format amount badge on spending page",
      body: "Adjusts formatting helper on SpendingLive.",
      files: [
        %{path: "lib/zaimu_tomo_web/live/spending_live/index.ex", additions: 5, deletions: 3}
      ],
      diff_body: "- format_old()\n+ format_new()"
    }

    facts = BlastRadius.analyze(pr_input)

    assert {:ok, jev} =
             JevClient.evaluate(pr_input, facts,
               api_key: "test-key",
               base_url: "https://api.typesafe.test",
               model: "jev-latest",
               req_http_options: [plug: {Req.Test, @req_stub}, retry: false]
             )

    assert jev.model == "jev-1.14.0"
    assert jev.blast_radius.score == 0.35
    assert jev.blast_radius.confidence == 0.91
    assert_in_delta jev.blast_radius.normalized_score, 0.35 / 3.0, 0.0001
    assert jev.hidden_risk == 0.04
    assert jev.test_integrity_risk == 0.02
    assert jev.intent_mismatch == 0.03
    assert jev.recommended_gate.choice == "auto_merge"
    assert jev.recommended_gate.probabilities["human_review"] == 0.01
    assert jev.usage.input_tokens == 620
    assert jev.usage.output_tokens == 24
  end

  test "returns :missing_api_key when api_key is absent" do
    pr_input = %{title: "fix: tiny", files: []}
    facts = BlastRadius.analyze(pr_input)

    assert {:error, :missing_api_key} = JevClient.evaluate(pr_input, facts, api_key: nil)
    assert {:error, :missing_api_key} = JevClient.evaluate(pr_input, facts, api_key: "")
  end

  test "rejects malformed Jev responses or out-of-range probabilities" do
    pr_input = %{title: "fix: tiny", files: []}
    facts = BlastRadius.analyze(pr_input)

    bad_eval = fn _model, _state, _questions, _opts ->
      {:ok,
       %ReqLLM.Response{
         id: "eval-bad",
         model: "jev-1.14.0",
         context: ReqLLM.Context.new(),
         object: %{
           "blast_radius" => %{
             "type" => "score",
             "score" => 5.0,
             "confidence" => 0.9,
             "probabilities" => %{"0" => 1.0}
           }
         },
         usage: %{}
       }}
    end

    assert {:error, :invalid_response} =
             JevClient.evaluate(pr_input, facts, api_key: "test-key", evaluator: bad_eval)
  end

  test "classifies HTTP errors, timeouts, and transport failures cleanly without leaking payloads" do
    pr_input = %{title: "fix: tiny", files: []}
    facts = BlastRadius.analyze(pr_input)

    for {error, expected} <- [
          {struct(ReqLLM.Error.API.Timeout, kind: :total, timeout: 500), :timeout},
          {struct(ReqLLM.Error.API.Request, status: 429, response_body: %{"secret" => "x"}),
           {:http, 429}},
          {struct(ReqLLM.Error.API.Request,
             cause: struct(ReqLLM.Error.API.Response, status: 401)
           ), {:http, 401}},
          {struct(ReqLLM.Error.API.Request, cause: %Req.TransportError{reason: :econnrefused}),
           :transport}
        ] do
      assert {:error, ^expected} =
               JevClient.evaluate(pr_input, facts,
                 api_key: "test-key",
                 evaluator: fn _, _, _, _ -> {:error, error} end
               )
    end
  end

  test "assembles bounded fallback diff from file patches and summarizes mix.lock deltas" do
    pr_input = %{
      title: "chore(deps): bump patch updates",
      body: "Routine bump.",
      files: [
        %{
          path: "mix.exs",
          additions: 1,
          deletions: 1,
          patch: "@@ -1 +1 @@\n- {:req_llm, \"~> 1.30\"}\n+ {:req_llm, \"~> 1.31\"}"
        },
        %{
          path: "mix.lock",
          additions: 1,
          deletions: 1,
          patch:
            "-  \"req_llm\": {:hex, :req_llm, \"1.30.0\", \"aaa\", [:mix], [], \"hexpm\", \"bbb\"},\n+  \"req_llm\": {:hex, :req_llm, \"1.31.0\", \"ccc\", [:mix], [], \"hexpm\", \"ddd\"},"
        },
        %{path: "assets/package-lock.json", additions: 10, deletions: 10, patch: "ignored"}
      ]
    }

    facts = BlastRadius.analyze(pr_input)
    state = JevClient.build_state(pr_input, facts)

    assert state["diff"] =~ "--- mix.exs"
    assert state["diff"] =~ "--- mix.lock (summarized package version deltas)"
    assert state["diff"] =~ "  req_llm: 1.30.0 -> 1.31.0 (minor)"
    assert state["diff"] =~ "[TRUNCATED: omitted/clipped files: assets/package-lock.json]"
    refute state["diff"] =~ "ignored"
    assert state["metrics"]["diff_complete"] == false
    assert state["metrics"]["diff_truncated"] == true
    assert state["metrics"]["diff_omitted_files"] == ["assets/package-lock.json"]
  end

  test "build_state preserves truncation markers when over-budget diff_body is supplied" do
    oversized = String.duplicate("a", 35_000)

    pr_input = %{
      title: "refactor: big module edit",
      body: "Cleanup",
      diff_body: oversized,
      files: [
        %{path: "lib/zaimu_tomo_web/live/spending_live/index.ex", additions: 500, deletions: 100}
      ]
    }

    facts = BlastRadius.analyze(pr_input)
    state = JevClient.build_state(pr_input, facts)

    assert facts.diff_complete? == false
    assert facts.diff_truncated? == true
    assert String.length(state["diff"]) <= 32_000
    assert state["diff"] =~ "[TRUNCATED:"
    assert state["metrics"]["diff_complete"] == false
    assert state["metrics"]["diff_truncated"] == true
  end

  test "deserialize_assessment/1 validates and rehydrates JSON maps into atom-keyed structs" do
    json_map = %{
      "model" => "jev-1.14.0",
      "usage" => %{"input_tokens" => 500, "output_tokens" => 120, "total_tokens" => 620},
      "blast_radius" => %{
        "score" => 0.9,
        "confidence" => 0.85,
        "probabilities" => %{"0" => 0.4, "1" => 0.5, "2" => 0.1, "3" => 0.0}
      },
      "hidden_risk" => 0.12,
      "test_integrity_risk" => 0.04,
      "intent_mismatch" => 0.05,
      "recommended_gate" => %{
        "choice" => "ai_rubric_review",
        "confidence" => 0.72,
        "probabilities" => %{
          "auto_merge" => 0.2,
          "ai_rubric_review" => 0.72,
          "human_review" => 0.08
        }
      }
    }

    assert {:ok, jev} = JevClient.deserialize_assessment(json_map)
    assert jev.model == "jev-1.14.0"
    assert jev.usage.total_tokens == 620
    assert jev.blast_radius.score == 0.9
    assert_in_delta jev.blast_radius.normalized_score, 0.3, 0.0001
    assert jev.recommended_gate.choice == "ai_rubric_review"

    assert {:error, :invalid_response} = JevClient.deserialize_assessment(%{"hidden_risk" => 2.0})
    assert {:error, :invalid_response} = JevClient.deserialize_assessment(nil)
  end
end
