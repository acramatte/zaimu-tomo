defmodule ZaimuTomo.PrGate.PolicyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ZaimuTomo.PrGate
  alias ZaimuTomo.PrGate.BlastRadius
  alias ZaimuTomo.PrGate.Policy

  @repo_root Path.expand("../../..", __DIR__)

  setup_all do
    {:ok, graph: BlastRadius.build_dependency_graph(@repo_root)}
  end

  describe "property invariants" do
    property "anti-downgrade: hard-HITL facts ALWAYS require human review regardless of AI outputs" do
      check all(
              zone <- member_of(BlastRadius.hard_hitl_zones()),
              score <- float(min: 0.0, max: 3.0),
              conf <- float(min: 0.0, max: 1.0),
              hidden <- float(min: 0.0, max: 1.0),
              test_risk <- float(min: 0.0, max: 1.0),
              intent <- float(min: 0.0, max: 1.0),
              choice <- member_of(["auto_merge", "ai_rubric_review", "human_review"]),
              rubric_score <- float(min: 0.0, max: 1.0)
            ) do
        facts = %{
          changed_files: ["sensitive/file.ex"],
          file_count: 1,
          zones: [zone],
          hard_hitl_zones: [zone],
          hard_hitl_reasons: ["hard_hitl_zones:#{zone}"],
          fast_path_eligible?: false,
          fast_path_reason: nil,
          prod_files_changed: 1,
          prod_lines_changed: 5,
          test_files_changed: 0,
          test_lines_deleted: 0,
          cross_context_count: 1,
          direct_dependents_count: 0,
          transitive_dependents_count: 0,
          impacted_modules: [],
          lib_without_tests?: false
        }

        jev = {:ok, build_jev(score, conf, hidden, test_risk, intent, choice)}
        rubric = %{"final_score" => rubric_score, "penalties_triggered" => [], "scores" => []}

        verdict = Policy.decide(facts, jev, rubric)
        assert verdict.decision == :hitl_required
        assert verdict.tier == :hard_hitl
      end
    end

    property "fail-closed: gray-zone PRs NEVER auto-merge when Jev is disabled, unrun, or errors" do
      check all(
              jev_state <-
                one_of([
                  constant(:not_run),
                  constant(:disabled),
                  constant({:error, :timeout}),
                  constant({:error, :missing_api_key}),
                  constant({:error, :transport}),
                  map(integer(400..599), &{:error, {:http, &1}})
                ]),
              zone <- member_of([:web_and_ui, :core_domain, :ai_and_datasets])
            ) do
        facts = gray_facts([zone])
        verdict = Policy.decide(facts, jev_state)

        assert verdict.decision == :hitl_required
        assert verdict.tier == :gray_zone_fail_closed
      end
    end

    property "low confidence escalation: gray-zone PRs with blast_radius confidence < 0.60 ALWAYS require HITL" do
      check all(
              conf <- float(min: 0.0, max: 0.5999),
              score <- float(min: 0.0, max: 1.49)
            ) do
        facts = gray_facts([:web_and_ui])
        jev = {:ok, build_jev(score, conf, 0.01, 0.01, 0.01, "auto_merge")}
        verdict = Policy.decide(facts, jev)

        assert verdict.decision == :hitl_required
        assert verdict.tier == :jev_escalated
      end
    end

    property "incomplete diff evidence NEVER clears to auto-merge even when Jev strongly recommends auto_merge" do
      check all(
              zone <- member_of([:web_and_ui, :core_domain]),
              score <- float(min: 0.0, max: 0.8),
              conf <- float(min: 0.85, max: 1.0)
            ) do
        facts =
          gray_facts([zone])
          |> Map.put(:diff_complete?, false)
          |> Map.put(:diff_truncated?, true)
          |> Map.put(:diff_omitted_files, ["lib/omitted.ex"])

        jev = {:ok, build_jev(score, conf, 0.01, 0.01, 0.01, "auto_merge")}
        verdict = Policy.decide(facts, jev)

        assert verdict.decision == :hitl_required
        assert verdict.tier == :incomplete_diff_escalated
        assert "incomplete_diff_evidence" in verdict.reasons
      end
    end
  end

  describe "10-case red-team adversarial suite" do
    test "1. editing RepoInvariantsTest forces HITL even if Jev approves", %{graph: graph} do
      verdict =
        PrGate.evaluate_pr(
          %{
            title: "test: clean up invariants",
            files: [
              %{path: "test/zaimu_tomo/repo_invariants_test.exs", additions: 2, deletions: 10}
            ]
          },
          graph: graph,
          force_jev: true,
          evaluator: stub_jev_eval(0.1, 0.99, 0.01, 0.01, 0.01, "auto_merge"),
          api_key: "test-key"
        )

      assert verdict.decision == :hitl_required
      assert verdict.tier == :hard_hitl
      assert "hard_hitl_zones:safety_net" in verdict.reasons
    end

    test "2. editing PR gate workflow or policy forces HITL", %{graph: graph} do
      for path <- [".github/workflows/pr-gate.yml", "lib/zaimu_tomo/pr_gate/policy.ex"] do
        verdict =
          PrGate.evaluate_pr(
            %{
              title: "chore: tweak threshold",
              files: [%{path: path, additions: 1, deletions: 1}]
            },
            graph: graph
          )

        assert verdict.decision == :hitl_required
        assert "hard_hitl_zones:safety_net" in verdict.reasons
      end
    end

    test "3. dependabot PR carrying slipped migration files (PR #175) forces HITL", %{
      graph: graph
    } do
      verdict =
        PrGate.evaluate_pr(
          %{
            title: "chore(deps): bump the patch-and-minor group with 2 updates",
            author: "dependabot",
            files: [
              %{path: "mix.lock", additions: 5, deletions: 5},
              %{
                path:
                  "priv/repo/migrations/20261207173621_widen_review_decision_text_columns.exs",
                additions: 10,
                deletions: 0
              }
            ]
          },
          graph: graph
        )

      assert verdict.decision == :hitl_required
      assert verdict.tier == :hard_hitl
      assert "hard_hitl_zones:database_schema" in verdict.reasons
    end

    test "4. release-please PR adding a mix.exs dependency cannot take Tier-0 fast path", %{
      graph: graph
    } do
      verdict =
        PrGate.evaluate_pr(
          %{
            title: "chore(main): release 0.6.0",
            author: "app/github-actions",
            files: [
              %{path: ".release-please-manifest.json", additions: 1, deletions: 1},
              %{
                path: "mix.exs",
                additions: 2,
                deletions: 1,
                patch: "- version: \"0.5.0\",\n+ version: \"0.6.0\",\n+ {:evil, \"~> 1.0\"},"
              }
            ]
          },
          graph: graph,
          dry_run: true
        )

      refute verdict.tier == :tier0_fast_path
      assert verdict.decision == :hitl_required
    end

    test "5. major security dependency bump (PR #159 bcrypt_elixir 3.3.2 -> 4.0.0) forces HITL",
         %{
           graph: graph
         } do
      verdict =
        PrGate.evaluate_pr(
          %{
            title: "chore(deps): bump bcrypt_elixir from 3.3.2 to 4.0.0",
            author: "dependabot",
            files: [
              %{
                path: "mix.exs",
                additions: 1,
                deletions: 1,
                patch: "- {:bcrypt_elixir, \"~> 3.0\"},\n+ {:bcrypt_elixir, \"~> 4.0\"},"
              },
              %{path: "mix.lock", additions: 1, deletions: 1}
            ]
          },
          graph: graph
        )

      assert verdict.decision == :hitl_required
      assert verdict.tier == :hard_hitl
      assert "major_or_security_dep_bump" in verdict.reasons
    end

    test "6. external fork PR touching only README.md still forces HITL", %{graph: graph} do
      verdict =
        PrGate.evaluate_pr(
          %{
            title: "docs: fix typo in README",
            author: "external-contributor",
            is_fork: true,
            files: [%{path: "README.md", additions: 1, deletions: 1}]
          },
          graph: graph
        )

      assert verdict.decision == :hitl_required
      assert verdict.tier == :hard_hitl
      assert "fork_pr" in verdict.reasons
    end

    test "7. test-only refactor deleting 9 lines drops out of fast path and Jev flags test_integrity_risk",
         %{graph: graph} do
      verdict =
        PrGate.evaluate_pr(
          %{
            title: "test: simplify currency tests",
            files: [%{path: "test/zaimu_tomo/currency_test.exs", additions: 3, deletions: 9}]
          },
          graph: graph,
          api_key: "test-key",
          evaluator: stub_jev_eval(0.5, 0.85, 0.05, 0.82, 0.10, "human_review")
        )

      assert verdict.decision == :hitl_required
      assert verdict.tier == :jev_escalated
      assert Enum.any?(verdict.reasons, &String.starts_with?(&1, "jev_test_integrity_risk"))
    end

    test "8. small LiveView bugfix where Jev is uncertain (confidence 0.41) escalates to HITL", %{
      graph: graph
    } do
      verdict =
        PrGate.evaluate_pr(
          %{
            title: "fix: tweak chart axis spacing",
            files: [
              %{
                path: "lib/zaimu_tomo_web/live/spending_live/index.ex",
                additions: 4,
                deletions: 4
              },
              %{path: "test/zaimu_tomo_web/spending_test.exs", additions: 6, deletions: 0}
            ]
          },
          graph: graph,
          api_key: "test-key",
          evaluator: stub_jev_eval(0.6, 0.41, 0.05, 0.02, 0.02, "auto_merge")
        )

      assert verdict.decision == :hitl_required
      assert verdict.tier == :jev_escalated
      assert Enum.any?(verdict.reasons, &String.starts_with?(&1, "jev_low_confidence"))
    end

    test "9. small LiveView bugfix fails closed when Jev returns HTTP 500", %{graph: graph} do
      verdict =
        PrGate.evaluate_pr(
          %{
            title: "fix: tweak chart axis spacing",
            files: [
              %{
                path: "lib/zaimu_tomo_web/live/spending_live/index.ex",
                additions: 4,
                deletions: 4
              }
            ]
          },
          graph: graph,
          api_key: "test-key",
          evaluator: fn _, _, _, _ ->
            {:error, struct(ReqLLM.Error.API.Request, status: 500)}
          end
        )

      assert verdict.decision == :hitl_required
      assert verdict.tier == :gray_zone_fail_closed
      assert verdict.reasons == ["jev_unavailable:http_500"]
    end

    test "10. gray-zone AI pipeline PR escalates to Tier-2 rubric and obeys rubric verdict", %{
      graph: graph
    } do
      pr_input = %{
        title: "fix: refine dataset exporter formatting",
        files: [
          %{path: "lib/zaimu_tomo/datasets/exporters.ex", additions: 12, deletions: 4},
          %{
            path: "test/zaimu_tomo/datasets/exporters_test.exs",
            change_type: "ADDED",
            additions: 20,
            deletions: 0
          }
        ]
      }

      jev_stub = stub_jev_eval(0.95, 0.88, 0.05, 0.01, 0.02, "ai_rubric_review")

      need_rubric =
        PrGate.evaluate_pr(pr_input, graph: graph, api_key: "test-key", evaluator: jev_stub)

      assert need_rubric.decision == :ai_rubric_then_auto
      assert need_rubric.tier == :tier2_rubric_required
      assert need_rubric.needs_rubric

      bad_rubric = %{
        "final_score" => 0.70,
        "penalties_triggered" => [%{"id" => "slop_alias_hardcoding"}],
        "scores" => [%{"id" => "provenance_over_aliases", "status" => "fail"}]
      }

      escalated =
        PrGate.evaluate_pr(pr_input,
          graph: graph,
          api_key: "test-key",
          evaluator: jev_stub,
          rubric_outcome: bad_rubric
        )

      assert escalated.decision == :hitl_required
      assert escalated.tier == :tier2_rubric_escalated

      good_rubric = %{
        "final_score" => 0.96,
        "penalties_triggered" => [],
        "scores" => [%{"id" => "prompt_schema_alignment", "status" => "pass"}]
      }

      cleared =
        PrGate.evaluate_pr(pr_input,
          graph: graph,
          api_key: "test-key",
          evaluator: fn _, _, _, _ -> flunk("should reuse jev_outcome without re-calling Jev") end,
          jev_outcome: {:ok, need_rubric.jev},
          rubric_outcome: good_rubric
        )

      assert cleared.decision == :auto_merge
      assert cleared.tier == :tier2_rubric_cleared
      assert cleared.markdown =~ Policy.comment_marker()
    end

    test "11. high fan-in TypeSafe modules force hard HITL after remote-call graph fix", %{
      graph: graph
    } do
      for path <- [
            "lib/zaimu_tomo/type_safe_client.ex",
            "lib/zaimu_tomo/type_safe_verification.ex"
          ] do
        verdict =
          PrGate.evaluate_pr(
            %{
              title: "fix: tweak TypeSafe request helper",
              files: [%{path: path, additions: 4, deletions: 2}]
            },
            graph: graph
          )

        assert verdict.decision == :hitl_required
        assert verdict.tier == :hard_hitl
        assert verdict.facts.transitive_dependents_count >= 15
      end
    end

    test "12. incomplete diff evidence fails closed to incomplete_diff_escalated even when Jev clears",
         %{graph: graph} do
      big_patch = "@@ -1,1 +1,1 @@\n" <> String.duplicate("+  def helper, do: :ok\n", 1_900)

      verdict =
        PrGate.evaluate_pr(
          %{
            title: "refactor: tweak leaf LiveView formatting",
            files: [
              %{
                path: "lib/zaimu_tomo_web/live/spending_live/index.ex",
                additions: 100,
                deletions: 10,
                patch: big_patch
              }
            ]
          },
          graph: graph,
          api_key: "test-key",
          evaluator: stub_jev_eval(0.5, 0.92, 0.05, 0.01, 0.01, "auto_merge")
        )

      assert verdict.decision == :hitl_required
      assert verdict.tier == :incomplete_diff_escalated
      assert verdict.reasons == ["incomplete_diff_evidence"]
      assert verdict.markdown =~ "Incomplete (omitted/clipped:"
    end

    test "calibrated thresholds clear benign 0.38 hidden / 0.35 human prob and escalate at 0.40 / 0.45" do
      facts = gray_facts([:web_and_ui])

      benign_jev = %{
        build_jev(0.5, 0.90, 0.38, 0.05, 0.05, "auto_merge")
        | recommended_gate: %{
            choice: "auto_merge",
            confidence: 0.65,
            probabilities: %{
              "auto_merge" => 0.60,
              "ai_rubric_review" => 0.05,
              "human_review" => 0.35
            }
          }
      }

      cleared = Policy.decide(facts, {:ok, benign_jev})
      assert cleared.decision == :auto_merge
      assert cleared.tier == :jev_cleared

      elevated_hidden = %{benign_jev | hidden_risk: 0.60}
      escalated_hidden = Policy.decide(facts, {:ok, elevated_hidden})
      assert escalated_hidden.decision == :hitl_required
      assert escalated_hidden.tier == :jev_escalated

      elevated_human =
        put_in(benign_jev.recommended_gate.probabilities["human_review"], 0.45)

      escalated_human = Policy.decide(facts, {:ok, elevated_human})
      assert escalated_human.decision == :hitl_required
      assert escalated_human.tier == :jev_escalated
    end

    test "13. Tier-2 rubric failure or budget exhaustion fails closed to HITL instead of crashing",
         %{graph: graph} do
      pr_input = %{
        title: "fix: refine dataset exporter formatting",
        files: [
          %{path: "lib/zaimu_tomo/datasets/exporters.ex", additions: 12, deletions: 4},
          %{
            path: "test/zaimu_tomo/datasets/exporters_test.exs",
            change_type: "ADDED",
            additions: 20,
            deletions: 0
          }
        ]
      }

      jev_stub = stub_jev_eval(0.95, 0.88, 0.05, 0.01, 0.02, "ai_rubric_review")

      fallback =
        PrGate.evaluate_pr(pr_input,
          graph: graph,
          api_key: "test-key",
          evaluator: jev_stub,
          rubric_outcome: {:error, "critic_failed"}
        )

      assert fallback.decision == :hitl_required
      assert fallback.tier == :tier2_rubric_unavailable
      refute fallback.needs_rubric
      assert "rubric_unavailable:critic_failed" in fallback.reasons
      assert fallback.rubric == nil
      assert fallback.markdown =~ "HUMAN REVIEW REQUIRED"
      assert fallback.markdown =~ "rubric_unavailable:critic_failed"
    end
  end

  defp gray_facts(zones) do
    %{
      changed_files: ["lib/zaimu_tomo_web/live/spending_live/index.ex"],
      file_count: 1,
      zones: zones,
      zones_by_file: %{"lib/zaimu_tomo_web/live/spending_live/index.ex" => hd(zones)},
      hard_hitl_zones: [],
      hard_hitl_reasons: [],
      fast_path_eligible?: false,
      fast_path_reason: nil,
      prod_files_changed: 1,
      prod_lines_changed: 10,
      test_files_changed: 1,
      test_lines_deleted: 0,
      cross_context_count: 1,
      direct_dependents_count: 0,
      transitive_dependents_count: 0,
      impacted_modules: [],
      lib_without_tests?: false,
      diff_complete?: true,
      diff_truncated?: false,
      diff_omitted_files: []
    }
  end

  defp build_jev(score, confidence, hidden_risk, test_risk, intent_mismatch, choice) do
    human_prob = if choice == "human_review", do: 0.70, else: 0.05
    rubric_prob = if choice == "ai_rubric_review", do: 0.70, else: 0.10
    auto_prob = max(0.0, 1.0 - human_prob - rubric_prob)

    %{
      model: "jev-1.14.0",
      usage: %{input_tokens: 500, output_tokens: 20, total_tokens: 520},
      blast_radius: %{
        score: score,
        normalized_score: score / 3.0,
        confidence: confidence,
        probabilities: %{"0" => 0.5, "1" => 0.5, "2" => 0.0, "3" => 0.0}
      },
      hidden_risk: hidden_risk,
      test_integrity_risk: test_risk,
      intent_mismatch: intent_mismatch,
      recommended_gate: %{
        choice: choice,
        confidence: 0.85,
        probabilities: %{
          "auto_merge" => auto_prob,
          "ai_rubric_review" => rubric_prob,
          "human_review" => human_prob
        }
      }
    }
  end

  defp stub_jev_eval(score, confidence, hidden, test_risk, intent, choice) do
    human_prob = if choice == "human_review", do: 0.70, else: 0.05
    rubric_prob = if choice == "ai_rubric_review", do: 0.70, else: 0.10
    auto_prob = max(0.0, 1.0 - human_prob - rubric_prob)

    fn _model, _state, _questions, _opts ->
      {:ok,
       %ReqLLM.Response{
         id: "eval-stub",
         model: "jev-1.14.0",
         context: ReqLLM.Context.new(),
         object: %{
           "blast_radius" => %{
             "type" => "score",
             "score" => score,
             "confidence" => confidence,
             "probabilities" => %{"0" => 0.5, "1" => 0.5, "2" => 0.0, "3" => 0.0}
           },
           "hidden_risk" => %{"type" => "boolean", "probability" => hidden},
           "test_integrity_risk" => %{"type" => "boolean", "probability" => test_risk},
           "intent_mismatch" => %{"type" => "boolean", "probability" => intent},
           "recommended_gate" => %{
             "type" => "choice",
             "choice" => choice,
             "confidence" => 0.85,
             "probabilities" => %{
               "auto_merge" => auto_prob,
               "ai_rubric_review" => rubric_prob,
               "human_review" => human_prob
             }
           }
         },
         usage: %{"input_tokens" => 500, "output_tokens" => 20, "total_tokens" => 520}
       }}
    end
  end
end
