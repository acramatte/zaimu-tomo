defmodule ZaimuTomo.PrGate.OutcomeReportTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.ZaimuTomo.PrGate.Report
  alias ZaimuTomo.PrGate.OutcomeReport
  alias ZaimuTomo.PrGate.Telemetry

  @sha_a "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  @sha_b "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  @sha_c "cccccccccccccccccccccccccccccccccccccccc"

  describe "classify_pr/3" do
    test "classifies clean solo maintainer merge as merged_clean" do
      pr =
        pr_fixture(205, %{
          comment_body:
            gate_comment(:hitl_required, :hard_hitl, ["hard_hitl_zones:safety_net"], @sha_a),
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
          comment_body: gate_comment(:hitl_required, :hard_hitl, ["zone:x"], @sha_a),
          reviews: [%{"author" => human("reviewer"), "state" => "CHANGES_REQUESTED"}]
        })

      assert OutcomeReport.classify_pr(changes_req).outcome == :merged_with_changes

      with_thread =
        pr_fixture(2, %{
          comment_body: gate_comment(:hitl_required, :hard_hitl, ["zone:x"], @sha_a),
          comment_created_at: "2026-12-18T11:00:00Z",
          review_thread_comments: [
            %{
              "author" => human("reviewer"),
              "body" => "Please guard nil here.",
              "createdAt" => "2026-12-18T11:30:00Z"
            }
          ]
        })

      assert OutcomeReport.classify_pr(with_thread).outcome == :merged_with_changes

      with_comment =
        pr_fixture(3, %{
          comment_body: gate_comment(:hitl_required, :hard_hitl, ["zone:x"], @sha_a),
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
          comment_body: gate_comment(:hitl_required, :hard_hitl, ["zone:x"], @sha_a),
          comment_created_at: "2026-12-18T11:00:00Z",
          commits: [commit(@sha_b, "2026-12-18T11:10:00Z", "acramatte")],
          head_sha: @sha_b
        })

      entry = OutcomeReport.classify_pr(with_commit)
      assert entry.outcome == :merged_with_changes
      assert entry.post_gate_commits == 1
      assert entry.evaluated_sha_stale?
    end

    test "ignores bot review threads, pre-gate threads, post-merge comments/reviews, and approval-only comments" do
      pr =
        pr_fixture(5, %{
          comment_body: gate_comment(:hitl_required, :hard_hitl, ["zone:x"], @sha_a),
          comment_created_at: "2026-12-18T11:00:00Z",
          merged_at: "2026-12-18T15:00:00Z",
          review_thread_comments: [
            %{
              "author" => %{"login" => "entire", "__typename" => "Bot"},
              "body" => "Bot finding",
              "createdAt" => "2026-12-18T12:00:00Z"
            },
            %{
              "author" => human("reviewer"),
              "body" => "Early note",
              "createdAt" => "2026-12-18T10:30:00Z"
            },
            %{
              "author" => human("reviewer"),
              "body" => "Post-merge note",
              "createdAt" => "2026-12-18T16:00:00Z"
            },
            %{
              "author" => human("reviewer"),
              "body" => "LGTM!",
              "createdAt" => "2026-12-18T12:30:00Z"
            }
          ],
          extra_comments: [
            %{
              "author" => human("acramatte"),
              "body" => "Deployed to prod",
              "createdAt" => "2026-12-18T15:30:00Z"
            },
            %{
              "author" => human("reviewer"),
              "body" => "Looks good to me.",
              "createdAt" => "2026-12-18T12:15:00Z"
            },
            %{
              "author" => human("reviewer"),
              "body" => "+1",
              "createdAt" => "2026-12-18T12:20:00Z"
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

    test "anchors on the first policy verdict rather than earlier ci_failed edits (#220)" do
      ci_pending = gate_comment(:hitl_required, :ci_failed, ["ci_pending"], @sha_a)
      hard_hitl = gate_comment(:hitl_required, :hard_hitl, ["hard_hitl_zones:safety_net"], @sha_b)

      pr =
        pr_fixture(220, %{
          comment_body: hard_hitl,
          comment_created_at: "2026-12-31T23:51:45Z",
          comment_updated_at: "2027-01-01T00:18:00Z",
          comment_edits: [
            %{"editedAt" => "2027-01-01T00:18:00Z", "diff" => hard_hitl},
            %{"editedAt" => "2026-12-31T23:51:45Z", "diff" => ci_pending}
          ],
          commits: [
            commit(@sha_a, "2026-12-31T23:51:24Z", "acramatte"),
            commit(@sha_b, "2027-01-01T00:15:38Z", "acramatte")
          ],
          head_sha: @sha_b,
          merged_at: "2027-01-01T00:25:00Z"
        })

      entry = OutcomeReport.classify_pr(pr)
      assert entry.post_gate_commits == 0
      assert entry.outcome == :merged_clean
      refute entry.evaluated_sha_stale?
    end

    test "does not count a pure rebase (identical git patch-id) as a human change (#201)" do
      hard_hitl = gate_comment(:hitl_required, :hard_hitl, ["hard_hitl_zones:safety_net"], @sha_b)

      pr =
        pr_fixture(201, %{
          comment_body: hard_hitl,
          comment_created_at: "2026-12-16T22:38:55Z",
          comment_updated_at: "2026-12-16T23:21:06Z",
          commits: [commit(@sha_b, "2026-12-16T23:16:07Z", "acramatte")],
          head_sha: @sha_b,
          merged_at: "2026-12-17T21:32:45Z",
          timeline_items: [
            %{
              "__typename" => "HeadRefForcePushedEvent",
              "createdAt" => "2026-12-16T23:17:03Z",
              "beforeCommit" => %{"oid" => @sha_a},
              "afterCommit" => %{"oid" => @sha_b}
            }
          ]
        })

      same_patch = fn
        @sha_a -> {:ok, "bd156ed8"}
        @sha_b -> {:ok, "bd156ed8"}
      end

      different_patch = fn
        @sha_a -> {:ok, "bd156ed8"}
        @sha_b -> {:ok, "99999999"}
      end

      rebased = OutcomeReport.classify_pr(pr, OutcomeReport.empty_reverts(), patch_id: same_patch)
      assert rebased.post_gate_commits == 0
      assert rebased.outcome == :merged_clean

      amended =
        OutcomeReport.classify_pr(pr, OutcomeReport.empty_reverts(), patch_id: different_patch)

      assert amended.post_gate_commits == 1
      assert amended.outcome == :merged_with_changes
    end

    test "flags legacy v0 comments as stale when commits or force-pushes follow the last comment update (#157, #182)" do
      v0_body = """
      <!-- zaimu-tomo-pr-gate -->
      ### PR Gate — **HUMAN REVIEW REQUIRED** (`hard_hitl`)

      **Reasons:** `hard_hitl_zones:safety_net`
      """

      stale_v0 =
        pr_fixture(182, %{
          comment_body: v0_body,
          comment_created_at: "2026-12-11T02:12:48Z",
          comment_updated_at: "2026-12-11T02:19:29Z",
          commits: [commit(@sha_a, "2026-12-16T21:56:57Z", "acramatte")],
          merged_at: "2026-12-16T22:15:54Z"
        })

      assert OutcomeReport.classify_pr(stale_v0).evaluated_sha_stale?

      fresh_v0 =
        pr_fixture(205, %{
          comment_body: v0_body,
          comment_created_at: "2026-12-18T11:01:36Z",
          comment_updated_at: "2026-12-18T11:01:36Z",
          commits: [commit(@sha_a, "2026-12-18T10:57:21Z", "acramatte")],
          merged_at: "2026-12-18T21:44:09Z"
        })

      refute OutcomeReport.classify_pr(fresh_v0).evaluated_sha_stale?
    end

    test "preserves historical HITL rules when a later edit stops triggering a rule (#221)" do
      earlier =
        gate_comment(
          :hitl_required,
          :hard_hitl,
          ["hard_hitl_zones:deploy_and_runtime", "prod_lines_changed=799>=400"],
          @sha_a
        )

      final =
        gate_comment(
          :hitl_required,
          :hard_hitl,
          ["hard_hitl_zones:deploy_and_runtime"],
          @sha_b
        )

      pr =
        pr_fixture(221, %{
          comment_body: final,
          comment_created_at: "2027-01-01T17:48:57Z",
          comment_updated_at: "2027-01-01T20:45:00Z",
          comment_edits: [
            %{"editedAt" => "2027-01-01T20:45:00Z", "diff" => final},
            %{"editedAt" => "2027-01-01T17:48:57Z", "diff" => earlier}
          ],
          commits: [commit(@sha_b, "2027-01-01T20:43:12Z", "acramatte")],
          head_sha: @sha_b,
          merged_at: "2027-01-01T20:50:00Z"
        })

      report = OutcomeReport.analyze([pr])
      assert Enum.any?(report.by_rule, &(&1.rule == "limit:prod_lines_changed"))
      assert Enum.any?(report.by_rule, &(&1.rule == "zone:deploy_and_runtime"))
    end

    test "returning to draft does not erase an earlier CHANGES_REQUESTED review" do
      pr =
        pr_fixture(70, %{
          comment_body:
            gate_comment(:hitl_required, :hard_hitl, ["hard_hitl_zones:safety_net"], @sha_b),
          comment_created_at: "2026-12-18T11:00:00Z",
          comment_updated_at: "2026-12-18T13:10:00Z",
          reviews: [
            %{
              "author" => human("reviewer"),
              "state" => "CHANGES_REQUESTED",
              "submittedAt" => "2026-12-18T11:30:00Z"
            }
          ],
          timeline_items: [
            %{"__typename" => "ConvertToDraftEvent", "createdAt" => "2026-12-18T11:40:00Z"},
            %{"__typename" => "ReadyForReviewEvent", "createdAt" => "2026-12-18T13:00:00Z"}
          ],
          head_sha: @sha_b,
          merged_at: "2026-12-18T14:00:00Z"
        })

      entry = OutcomeReport.classify_pr(pr)
      assert entry.changes_requested?
      assert entry.outcome == :merged_with_changes
    end

    test "does not count draft-phase commits before initial ReadyForReviewEvent as post-gate fixes" do
      pr =
        pr_fixture(10, %{
          comment_body: gate_comment(:hitl_required, :hard_hitl, ["zone:x"], @sha_b),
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
              :auto_merge,
              :tier0_fast_path,
              ["fast_path:release_please_only"],
              @sha_b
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
                },
                "committer" => %{
                  "name" => "GitHub",
                  "email" => "noreply@github.com",
                  "user" => nil
                }
              }
            }
          ],
          head_sha: @sha_b,
          merged_at: "2026-12-29T10:00:00Z"
        })

      entry = OutcomeReport.classify_pr(pr)
      assert entry.gate_category == :auto_clear
      assert entry.post_gate_commits == 0
      assert entry.outcome == :merged_clean
    end

    test "ignores custom GitHub App bot refresh commits only when author matches PR bot and committer is GitHub or same bot" do
      app_actor = %{
        "name" => "zaimu-tomo-release[bot]",
        "email" => "123456+zaimu-tomo-release[bot]@users.noreply.github.com",
        "user" => %{"login" => "zaimu-tomo-release[bot]"}
      }

      base = fn author ->
        %{
          author: author,
          comment_body:
            gate_comment(
              :auto_merge,
              :tier0_fast_path,
              ["fast_path:release_please_only"],
              @sha_b
            ),
          comment_created_at: "2027-01-01T10:00:00Z",
          head_sha: @sha_b,
          merged_at: "2027-01-01T14:00:00Z"
        }
      end

      classify_commit = fn pr_num, pr_author, author, committer ->
        commit_node =
          %{
            "oid" => @sha_b,
            "committedDate" => "2027-01-01T12:00:00Z",
            "messageHeadline" => "chore(main): release 0.10.0",
            "author" => author
          }
          |> then(fn c ->
            if committer == :omit, do: c, else: Map.put(c, "committer", committer)
          end)

        pr_fixture(pr_num, Map.put(base.(pr_author), :commits, [%{"commit" => commit_node}]))
        |> OutcomeReport.classify_pr()
      end

      rp_pr = %{"login" => "zaimu-tomo-release", "__typename" => "Bot"}
      dep_pr = %{"login" => "dependabot", "__typename" => "Bot"}

      # Allowed: same bot author with GitHub API/web-flow committer or same bot committer.
      for committer <- [
            %{"name" => "GitHub", "email" => "noreply@github.com", "user" => nil},
            %{
              "name" => "GitHub",
              "email" => "noreply@github.com",
              "user" => %{"login" => "web-flow"}
            },
            app_actor
          ] do
        entry = classify_commit.(220, rp_pr, app_actor, committer)
        assert entry.post_gate_commits == 0
        assert entry.outcome == :merged_clean
      end

      # Finding 1: human amend keeps bot as author but sets human as committer (linked, unlinked, or missing).
      for committer <- [
            %{
              "name" => "acramatte",
              "email" => "acramatte@users.noreply.github.com",
              "user" => %{"login" => "acramatte"}
            },
            %{"name" => "acramatte", "email" => "alexis@example.com", "user" => nil},
            %{
              "name" => "GitHub",
              "email" => "noreply@github.com",
              "user" => %{"login" => "acramatte"}
            },
            :omit
          ] do
        entry = classify_commit.(221, rp_pr, app_actor, committer)
        assert entry.post_gate_commits == 1
        assert entry.outcome == :merged_with_changes
      end

      # Finding 2: a different bot's commit (or committer) on a bot PR must still count.
      claude = %{
        "name" => "claude[bot]",
        "email" => "1+claude[bot]@users.noreply.github.com",
        "user" => %{"login" => "claude[bot]"}
      }

      copilot = %{
        "name" => "copilot-swe-agent[bot]",
        "email" => "2+copilot-swe-agent[bot]@users.noreply.github.com",
        "user" => %{"login" => "copilot-swe-agent[bot]"}
      }

      gh = %{"name" => "GitHub", "email" => "noreply@github.com", "user" => nil}

      for {pr_author, c_author, c_committer} <- [
            {dep_pr, claude, gh},
            {rp_pr, copilot, gh},
            {rp_pr, app_actor, copilot}
          ] do
        entry = classify_commit.(222, pr_author, c_author, c_committer)
        assert entry.post_gate_commits == 1
        assert entry.outcome == :merged_with_changes
      end

      # Human commit on bot PR still counts.
      human_edit =
        pr_fixture(
          223,
          Map.put(base.(rp_pr), :commits, [commit(@sha_b, "2027-01-01T12:00:00Z", "acramatte")])
        )

      changed_entry = OutcomeReport.classify_pr(human_edit)
      assert changed_entry.post_gate_commits == 1
      assert changed_entry.outcome == :merged_with_changes
    end

    test "classifies closed_unmerged, reverted_post_merge (PR number and SHA), and not_evaluated" do
      closed =
        pr_fixture(20, %{
          state: "CLOSED",
          merged: false,
          merged_at: nil,
          comment_body: gate_comment(:hitl_required, :hard_hitl, ["zone:x"], @sha_a)
        })

      assert OutcomeReport.classify_pr(closed).outcome == :closed_unmerged

      reverts = %{
        pr_numbers: MapSet.new([21]),
        commit_shas: MapSet.new(["deadbeef1234"])
      }

      by_num =
        pr_fixture(21, %{
          comment_body: gate_comment(:auto_merge, :jev_cleared, ["jev_cleared"], @sha_a)
        })

      assert OutcomeReport.classify_pr(by_num, reverts).outcome == :reverted_post_merge

      by_sha =
        pr_fixture(22, %{
          merge_sha: "deadbeef1234567890abcdef1234567890abcdef",
          comment_body: gate_comment(:auto_merge, :jev_cleared, ["jev_cleared"], @sha_a)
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
              :hitl_required,
              :hard_hitl,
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
              :hitl_required,
              :gray_zone_fail_closed,
              ["jev_unavailable::missing_api_key"],
              @sha_a
            )
        }),
        pr_fixture(103, %{
          merged_at: "2026-12-22T12:00:00Z",
          comment_body:
            gate_comment(:auto_merge, :tier0_fast_path, ["fast_path:docs_only"], @sha_a)
        }),
        pr_fixture(100, %{
          merged_at: "2026-11-01T12:00:00Z",
          comment_body:
            gate_comment(
              :hitl_required,
              :hard_hitl,
              ["hard_hitl_zones:database_schema"],
              @sha_a
            )
        })
      ]

      # Only 2 of the 3 evaluated PRs are policy verdicts (#101 and #103); #102 is operational.
      report = OutcomeReport.analyze(prs, since: "2026-12-01", min_sample_size: 2)
      assert report.total_prs == 3
      assert report.evaluated_prs == 3
      assert report.calibrated_prs == 2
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
      assert md =~ "**Ready for calibration:** 2/2 fresh policy PRs collected."
      assert md =~ "### Top HITL Trigger Rules"
      assert md =~ "`limit:prod_lines_changed`"
      assert md =~ "### Operational / Fail-Closed Gaps"
      assert md =~ "`jev_unavailable::missing_api_key`"

      not_ready = OutcomeReport.analyze(prs, since: "2026-12-01", min_sample_size: 30)
      refute not_ready.ready_for_tuning?
      assert OutcomeReport.render_markdown(not_ready) =~ "Collect more data before relaxing rules"
    end

    test "operational-only PRs never trigger ready_for_tuning? and truncation renders a warning" do
      operational_prs =
        for n <- 1..30 do
          pr_fixture(n, %{
            comment_body: gate_comment(:hitl_required, :ci_failed, ["ci_failure"], @sha_a)
          })
        end

      report =
        OutcomeReport.analyze(operational_prs,
          min_sample_size: 30,
          window_truncated?: true,
          fetch_limit: 50
        )

      assert report.evaluated_prs == 30
      assert report.calibrated_prs == 0
      refute report.ready_for_tuning?

      md = OutcomeReport.render_markdown(report)
      assert md =~ "0/30 fresh policy PRs"
      assert md =~ "GitHub pagination hit the fetch limit (50 PRs)"
    end

    test "keeps stale evaluated SHAs visible in entries but excludes them from calibration aggregates and readiness" do
      prs = [
        pr_fixture(201, %{
          comment_body:
            gate_comment(:auto_merge, :tier0_fast_path, ["fast_path:docs_only"], @sha_a),
          head_sha: @sha_a
        }),
        pr_fixture(202, %{
          comment_body:
            gate_comment(:hitl_required, :hard_hitl, ["hard_hitl_zones:safety_net"], @sha_a),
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
      assert md =~ "1/2 fresh policy PRs"
      assert md =~ "(1 stale excluded from aggregates)"
      assert md =~ "stale_sha"
    end
  end

  describe "revert detection" do
    test "parse_revert_log/1 handles GitHub and conventional revert commits without marking revert PRs as reverted" do
      raw =
        Enum.join(
          [
            "aaa\x1fRevert \"feat: add budgets (#123)\" (#456)\x1fThis reverts commit deadbeef1234.\x1e",
            "bbb\x1fRevert \"fix: direct commit without pr\" (#789)\x1fThis reverts commit cafebabe5678.\x1e",
            "ccc\x1fRevert \"Revert \\\"feat: x (#10)\\\" (#20)\" (#30)\x1fThis reverts commit 0123456789ab.\x1e",
            "ddd\x1frevert: undo broken change (#458)\x1fThis reverts commit #{@sha_c}.\x1e",
            "eee\x1frevert(pr-gate): undo #124 (#459)\x1fReverts #125.\x1e",
            "fff\x1fRevert feat: unquoted (#126) (#460)\x1f\x1e"
          ],
          ""
        )

      reverts = OutcomeReport.parse_revert_log(raw)
      for n <- [123, 20, 124, 125, 126], do: assert(MapSet.member?(reverts.pr_numbers, n))

      for n <- [456, 789, 30, 10, 458, 459, 460],
          do: refute(MapSet.member?(reverts.pr_numbers, n))

      assert MapSet.member?(reverts.commit_shas, "deadbeef1234")
      assert MapSet.member?(reverts.commit_shas, "cafebabe5678")
      assert MapSet.member?(reverts.commit_shas, "0123456789ab")
      assert MapSet.member?(reverts.commit_shas, @sha_c)
    end

    test "parse_commit_history_reverts/1 parses GraphQL default-branch history nodes" do
      nodes = [
        %{
          "oid" => @sha_a,
          "messageHeadline" => "revert: undo broken change (#500)",
          "messageBody" => "This reverts commit deadbeef1234.\nReverts acramatte/zaimu-tomo#123"
        }
      ]

      reverts = OutcomeReport.parse_commit_history_reverts(nodes)
      assert MapSet.member?(reverts.pr_numbers, 123)
      refute MapSet.member?(reverts.pr_numbers, 500)
      assert MapSet.member?(reverts.commit_shas, "deadbeef1234")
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
            gate_comment(:hitl_required, :hard_hitl, ["hard_hitl_zones:safety_net"], @sha_a)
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
      assert decoded["calibrated_prs"] == 1
      assert hd(decoded["entries"])["outcome"] == "merged_clean"
      assert File.read!(md_out) =~ "## PR Gate Outcome Funnel Report"
    end
  end

  defp gate_comment(decision, tier, reasons, head_sha)
       when is_atom(decision) and is_atom(tier) do
    verdict = %{
      decision: decision,
      tier: tier,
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
    comment_updated_at = Map.get(o, :comment_updated_at, comment_created_at)
    comment_edits = Map.get(o, :comment_edits, [])

    gate_comments =
      if comment_body do
        [
          %{
            "author" => %{"login" => "github-actions", "__typename" => "Bot"},
            "body" => comment_body,
            "createdAt" => comment_created_at,
            "updatedAt" => comment_updated_at,
            "userContentEdits" => %{"nodes" => comment_edits}
          }
        ]
      else
        []
      end

    ready_nodes =
      case Map.get(o, :ready_at) do
        nil -> []
        ts -> [%{"__typename" => "ReadyForReviewEvent", "createdAt" => ts}]
      end

    timeline_nodes = ready_nodes ++ Map.get(o, :timeline_items, [])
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
      "updatedAt" => Map.get(o, :updated_at, Map.get(o, :merged_at, "2026-12-18T15:00:00Z")),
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
      "timelineItems" => %{"nodes" => timeline_nodes}
    }
  end

  defp human(login), do: %{"login" => login, "__typename" => "User"}

  defp commit(oid, date, login) do
    %{
      "commit" => %{
        "oid" => oid,
        "committedDate" => date,
        "authoredDate" => date,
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
