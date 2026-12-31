defmodule ZaimuTomo.PrGate.OutcomeReportTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.ZaimuTomo.PrGate.Report
  alias ZaimuTomo.PrGate.OutcomeReport
  alias ZaimuTomo.PrGate.Telemetry

  @sha_a "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  @sha_b "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

  describe "classify_pr/2" do
    test "classifies clean solo maintainer merge as merged_clean" do
      pr =
        pr_fixture(205, %{
          comment_body:
            gate_comment("hitl_required", "hard_hitl", ["hard_hitl_zones:safety_net"], @sha_a),
          head_sha: @sha_a,
          reviews: [],
          commits: [commit(@sha_a, "2026-12-18T10:57:21Z", "acramatte")]
        })

      entry = OutcomeReport.classify_pr(pr)
      assert entry.evaluated?
      assert entry.outcome == :merged_clean
      assert entry.gate_category == :policy_hitl
      assert entry.canonical_rules == ["zone:safety_net"]
      refute entry.evaluated_sha_stale?
    end

    test "classifies CHANGES_REQUESTED, review threads, post-gate comments, and post-gate commits as merged_with_changes" do
      changes_req =
        pr_fixture(1, %{
          comment_body: gate_comment("hitl_required", "hard_hitl", ["zone:x"], @sha_a),
          reviews: [%{"author" => human("reviewer"), "state" => "CHANGES_REQUESTED"}]
        })

      assert OutcomeReport.classify_pr(changes_req).outcome == :merged_with_changes

      with_thread =
        pr_fixture(2, %{
          comment_body: gate_comment("hitl_required", "hard_hitl", ["zone:x"], @sha_a),
          comment_created_at: "2026-12-18T11:00:00Z",
          review_thread_comments: [
            %{"author" => human("reviewer"), "createdAt" => "2026-12-18T11:30:00Z"}
          ]
        })

      assert OutcomeReport.classify_pr(with_thread).outcome == :merged_with_changes

      with_comment =
        pr_fixture(3, %{
          comment_body: gate_comment("hitl_required", "hard_hitl", ["zone:x"], @sha_a),
          comment_created_at: "2026-12-18T11:00:00Z",
          extra_comments: [
            %{
              "author" => human("acramatte"),
              "body" => "Please tweak",
              "createdAt" => "2026-12-18T11:05:00Z"
            }
          ]
        })

      assert OutcomeReport.classify_pr(with_comment).outcome == :merged_with_changes

      with_commit =
        pr_fixture(4, %{
          comment_body: gate_comment("hitl_required", "hard_hitl", ["zone:x"], @sha_a),
          comment_created_at: "2026-12-18T11:00:00Z",
          commits: [commit(@sha_b, "2026-12-18T11:10:00Z", "acramatte")],
          head_sha: @sha_b
        })

      entry = OutcomeReport.classify_pr(with_commit)
      assert entry.outcome == :merged_with_changes
      assert entry.post_gate_commits == 1
      assert entry.evaluated_sha_stale?
    end

    test "ignores bot review threads, pre-gate threads, and post-merge comments or reviews" do
      pr =
        pr_fixture(5, %{
          comment_body: gate_comment("hitl_required", "hard_hitl", ["zone:x"], @sha_a),
          comment_created_at: "2026-12-18T11:00:00Z",
          merged_at: "2026-12-18T15:00:00Z",
          review_thread_comments: [
            %{
              "author" => %{"login" => "entire", "__typename" => "Bot"},
              "createdAt" => "2026-12-18T12:00:00Z"
            },
            %{"author" => human("reviewer"), "createdAt" => "2026-12-18T10:30:00Z"},
            %{"author" => human("reviewer"), "createdAt" => "2026-12-18T16:00:00Z"}
          ],
          extra_comments: [
            %{
              "author" => human("acramatte"),
              "body" => "Deployed to prod",
              "createdAt" => "2026-12-18T15:30:00Z"
            }
          ],
          reviews: [
            %{
              "author" => human("reviewer"),
              "state" => "CHANGES_REQUESTED",
              "submittedAt" => "2026-12-18T15:10:00Z"
            },
            %{
              "author" => %{"login" => "entire", "__typename" => "Bot"},
              "state" => "CHANGES_REQUESTED",
              "submittedAt" => "2026-12-18T12:00:00Z"
            }
          ]
        })

      entry = OutcomeReport.classify_pr(pr)
      assert entry.human_review_comments == 0
      refute entry.changes_requested?
      assert entry.outcome == :merged_clean
    end

    test "does not count draft-phase commits before ReadyForReviewEvent as post-gate fixes" do
      pr =
        pr_fixture(10, %{
          comment_body: gate_comment("hitl_required", "hard_hitl", ["zone:x"], @sha_b),
          comment_created_at: "2026-12-18T10:00:00Z",
          ready_at: "2026-12-18T12:00:00Z",
          commits: [commit(@sha_a, "2026-12-18T11:00:00Z", "acramatte")],
          head_sha: @sha_b
        })

      entry = OutcomeReport.classify_pr(pr)
      assert entry.post_gate_commits == 0
      assert entry.outcome == :merged_clean
    end

    test "does not misclassify bot-authored refreshes on bot PRs as human changes" do
      pr =
        pr_fixture(209, %{
          author: %{"login" => "github-actions", "__typename" => "Bot"},
          comment_body:
            gate_comment(
              "auto_merge",
              "tier0_fast_path",
              ["fast_path:release_please_only"],
              @sha_a
            ),
          comment_created_at: "2026-12-21T10:00:00Z",
          commits: [
            %{
              "commit" => %{
                "oid" => @sha_b,
                "committedDate" => "2026-12-28T20:00:00Z",
                "messageHeadline" => "chore(main): release 0.8.2",
                "author" => %{
                  "name" => "github-actions[bot]",
                  "email" => "bot@example.com",
                  "user" => nil
                }
              }
            }
          ],
          head_sha: @sha_b
        })

      entry = OutcomeReport.classify_pr(pr)
      assert entry.gate_category == :auto_clear
      assert entry.post_gate_commits == 0
      assert entry.outcome == :merged_clean
    end

    test "classifies closed_unmerged, reverted_post_merge (PR number and SHA), and not_evaluated" do
      closed =
        pr_fixture(20, %{
          state: "CLOSED",
          merged: false,
          merged_at: nil,
          comment_body: gate_comment("hitl_required", "hard_hitl", ["zone:x"], @sha_a)
        })

      assert OutcomeReport.classify_pr(closed).outcome == :closed_unmerged

      reverts = %{
        pr_numbers: MapSet.new([21]),
        commit_shas: MapSet.new(["deadbeef1234"])
      }

      by_num =
        pr_fixture(21, %{
          comment_body: gate_comment("auto_merge", "jev_cleared", ["jev_cleared"], @sha_a)
        })

      assert OutcomeReport.classify_pr(by_num, reverts).outcome == :reverted_post_merge

      by_sha =
        pr_fixture(22, %{
          merge_sha: "deadbeef1234567890abcdef1234567890abcdef",
          comment_body: gate_comment("auto_merge", "jev_cleared", ["jev_cleared"], @sha_a)
        })

      assert OutcomeReport.classify_pr(by_sha, reverts).outcome == :reverted_post_merge

      uneval = pr_fixture(23, %{comment_body: nil})
      entry = OutcomeReport.classify_pr(uneval, reverts)
      refute entry.evaluated?
      assert entry.outcome == :not_evaluated
    end
  end

  describe "analyze/2 and render_markdown/1" do
    test "aggregates categories, tiers, deduplicated canonical rules, operational issues, and since filter" do
      prs = [
        pr_fixture(101, %{
          merged_at: "2026-12-20T12:00:00Z",
          comment_body:
            gate_comment(
              "hitl_required",
              "hard_hitl",
              [
                "hard_hitl_zones:auth_and_security,safety_net",
                "prod_lines_changed=500>=400",
                "prod_lines_changed=500>=400"
              ],
              @sha_a
            )
        }),
        pr_fixture(102, %{
          merged_at: "2026-12-21T12:00:00Z",
          comment_body:
            gate_comment(
              "hitl_required",
              "gray_zone_fail_closed",
              ["jev_unavailable::missing_api_key"],
              @sha_a
            )
        }),
        pr_fixture(103, %{
          merged_at: "2026-12-22T12:00:00Z",
          comment_body:
            gate_comment("auto_merge", "tier0_fast_path", ["fast_path:docs_only"], @sha_a)
        }),
        pr_fixture(100, %{
          merged_at: "2026-11-01T12:00:00Z",
          comment_body:
            gate_comment(
              "hitl_required",
              "hard_hitl",
              ["hard_hitl_zones:database_schema"],
              @sha_a
            )
        })
      ]

      report = OutcomeReport.analyze(prs, since: "2026-12-01", min_sample_size: 3)
      assert report.total_prs == 3
      assert report.evaluated_prs == 3
      assert report.ready_for_tuning?
      assert report.schema_counts == %{v0: 0, v1: 3}

      limit_rule = Enum.find(report.by_rule, &(&1.rule == "limit:prod_lines_changed"))
      assert limit_rule.total == 1
      assert limit_rule.merged_clean == 1
      assert limit_rule.clean_merge_pct == 100.0

      assert report.operational_issues == [
               %{reason: "jev_unavailable::missing_api_key", count: 1, pr_numbers: [102]}
             ]

      md = OutcomeReport.render_markdown(report)
      assert md =~ "**Ready for calibration:** 3/3 evaluated PRs collected."
      assert md =~ "### Top HITL Trigger Rules"
      assert md =~ "`limit:prod_lines_changed`"
      assert md =~ "### Operational / Fail-Closed Gaps"
      assert md =~ "`jev_unavailable::missing_api_key`"

      not_ready = OutcomeReport.analyze(prs, since: "2026-12-01", min_sample_size: 30)
      refute not_ready.ready_for_tuning?
      assert OutcomeReport.render_markdown(not_ready) =~ "Collect more data before relaxing rules"
    end

    test "keeps stale evaluated SHAs visible in entries but excludes them from calibration aggregates and readiness" do
      prs = [
        pr_fixture(201, %{
          comment_body:
            gate_comment("auto_merge", "tier0_fast_path", ["fast_path:docs_only"], @sha_a),
          head_sha: @sha_a
        }),
        pr_fixture(202, %{
          comment_body:
            gate_comment("hitl_required", "hard_hitl", ["hard_hitl_zones:safety_net"], @sha_a),
          head_sha: @sha_b
        })
      ]

      report = OutcomeReport.analyze(prs, min_sample_size: 2)
      assert report.evaluated_prs == 2
      assert report.calibrated_prs == 1
      assert report.stale_sha_count == 1
      refute report.ready_for_tuning?
      assert length(report.entries) == 2

      policy_cat = Enum.find(report.by_category, &(&1.category == :policy_hitl))
      assert policy_cat.total == 0
      assert report.by_rule == []

      md = OutcomeReport.render_markdown(report)
      assert md =~ "1/2 evaluated closed PRs"
      assert md =~ "(1 stale excluded from aggregates)"
      assert md =~ "stale_sha"
    end
  end

  describe "revert detection" do
    test "parse_revert_log/1 extracts only the reverted PR number, never the revert PR suffix" do
      raw =
        Enum.join(
          [
            "aaa\x1fRevert \"feat: add budgets (#123)\" (#456)\x1fThis reverts commit deadbeef1234.\x1e",
            "bbb\x1fRevert \"fix: direct commit without pr\" (#789)\x1fThis reverts commit cafebabe5678.\x1e",
            "ccc\x1fRevert \"Revert \\\"feat: x (#10)\\\" (#20)\" (#30)\x1fThis reverts commit 0123456789ab.\x1e"
          ],
          ""
        )

      reverts = OutcomeReport.parse_revert_log(raw)
      assert MapSet.member?(reverts.pr_numbers, 123)
      refute MapSet.member?(reverts.pr_numbers, 456)
      refute MapSet.member?(reverts.pr_numbers, 789)
      assert MapSet.member?(reverts.pr_numbers, 20)
      refute MapSet.member?(reverts.pr_numbers, 30)
      refute MapSet.member?(reverts.pr_numbers, 10)
      assert MapSet.member?(reverts.commit_shas, "deadbeef1234")
      assert MapSet.member?(reverts.commit_shas, "cafebabe5678")
      assert MapSet.member?(reverts.commit_shas, "0123456789ab")
    end

    test "detect_reverts_for_repo/2 skips local git history when target repo does not match origin" do
      repo_root = Path.expand("../../..", __DIR__)

      assert OutcomeReport.detect_reverts_for_repo(repo_root, "other-owner/other-repo") ==
               OutcomeReport.empty_reverts()
    end
  end

  describe "mix zaimu_tomo.pr_gate.report" do
    test "supports --input-json, --output-json, and --output-md offline" do
      tmp =
        Path.join(System.tmp_dir!(), "pr_gate_report_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)

      input_path = Path.join(tmp, "prs.json")
      json_out = Path.join(tmp, "report.json")
      md_out = Path.join(tmp, "report.md")

      prs = [
        pr_fixture(300, %{
          comment_body:
            gate_comment("hitl_required", "hard_hitl", ["hard_hitl_zones:safety_net"], @sha_a)
        })
      ]

      File.write!(input_path, Jason.encode!(prs))

      Report.run([
        "--input-json",
        input_path,
        "--output-json",
        json_out,
        "--output-md",
        md_out
      ])

      decoded = json_out |> File.read!() |> Jason.decode!()
      assert decoded["evaluated_prs"] == 1
      assert hd(decoded["entries"])["outcome"] == "merged_clean"
      assert File.read!(md_out) =~ "## PR Gate Outcome Funnel Report"
    end
  end

  defp gate_comment(decision, tier, reasons, head_sha) do
    verdict = %{
      decision: String.to_existing_atom(decision),
      tier: String.to_existing_atom(tier),
      reasons: reasons,
      facts: %{
        zones: [],
        hard_hitl_zones: [],
        prod_files_changed: 1,
        prod_lines_changed: 10,
        test_files_changed: 0,
        test_lines_deleted: 0,
        cross_context_count: 1,
        transitive_dependents_count: 0,
        diff_complete?: true
      },
      jev: nil,
      rubric: nil
    }

    "<!-- zaimu-tomo-pr-gate -->\n### PR Gate — **HUMAN REVIEW RECOMMENDED** (`#{tier}`)\n\n" <>
      Telemetry.encode_comment_meta(verdict, :shadow, head_sha: head_sha)
  end

  defp pr_fixture(number, overrides) do
    o = Map.new(overrides)
    comment_body = Map.get(o, :comment_body)
    comment_created_at = Map.get(o, :comment_created_at, "2026-12-18T11:00:00Z")

    gate_comments =
      if comment_body do
        [
          %{
            "author" => %{"login" => "github-actions", "__typename" => "Bot"},
            "body" => comment_body,
            "createdAt" => comment_created_at,
            "updatedAt" => comment_created_at
          }
        ]
      else
        []
      end

    ready_nodes =
      case Map.get(o, :ready_at) do
        nil -> []
        ts -> [%{"createdAt" => ts}]
      end

    thread_comments = Map.get(o, :review_thread_comments, [])

    thread_nodes =
      if thread_comments == [],
        do: [],
        else: [%{"comments" => %{"nodes" => thread_comments}}]

    %{
      "number" => number,
      "title" => Map.get(o, :title, "PR ##{number}"),
      "state" => Map.get(o, :state, "MERGED"),
      "merged" => Map.get(o, :merged, true),
      "mergedAt" => Map.get(o, :merged_at, "2026-12-18T15:00:00Z"),
      "createdAt" => "2026-12-18T10:00:00Z",
      "closedAt" => Map.get(o, :closed_at, "2026-12-18T15:00:00Z"),
      "author" => Map.get(o, :author, human("acramatte")),
      "headRefOid" => Map.get(o, :head_sha, @sha_a),
      "mergeCommit" => %{
        "oid" => Map.get(o, :merge_sha, "1111111111111111111111111111111111111111")
      },
      "comments" => %{"nodes" => gate_comments ++ Map.get(o, :extra_comments, [])},
      "reviews" => %{"nodes" => Map.get(o, :reviews, [])},
      "reviewThreads" => %{"nodes" => thread_nodes},
      "commits" => %{"nodes" => Map.get(o, :commits, [])},
      "timelineItems" => %{"nodes" => ready_nodes}
    }
  end

  defp human(login), do: %{"login" => login, "__typename" => "User"}

  defp commit(oid, date, login) do
    %{
      "commit" => %{
        "oid" => oid,
        "committedDate" => date,
        "messageHeadline" => "commit",
        "author" => %{
          "name" => login,
          "email" => "#{login}@example.com",
          "user" => %{"login" => login}
        }
      }
    }
  end
end
