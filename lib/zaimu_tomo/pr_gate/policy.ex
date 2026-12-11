defmodule ZaimuTomo.PrGate.Policy do
  @moduledoc """
  Pure deterministic decision policy combining `ZaimuTomo.PrGate.BlastRadius`
  facts, optional `ZaimuTomo.PrGate.JevClient` probabilities, and optional
  Tier-2 rubric scores into a monotonic merge/HITL gate verdict.

  Invariants:
    * Hard-HITL deterministic triggers always yield `:hitl_required` regardless
      of AI probabilities or rubric scores (anti-downgrade).
    * Gray-zone PRs always fail closed to `:hitl_required` when Jev is disabled,
      unrun, or errors.
    * Low Jev confidence escalates to `:hitl_required`.
  """

  @comment_marker "<!-- zaimu-tomo-pr-gate -->"

  @default_thresholds [
    max_blast_radius_score: 1.5,
    min_blast_radius_confidence: 0.60,
    max_hidden_risk: 0.40,
    max_test_integrity_risk: 0.30,
    max_intent_mismatch: 0.35,
    max_human_review_prob: 0.45,
    rubric_blast_radius_score: 0.75,
    min_rubric_score: 0.90
  ]

  @type decision :: :auto_merge | :ai_rubric_then_auto | :hitl_required
  @type tier ::
          :hard_hitl
          | :tier0_fast_path
          | :gray_zone_fail_closed
          | :incomplete_diff_escalated
          | :jev_escalated
          | :jev_cleared
          | :tier2_rubric_required
          | :tier2_rubric_cleared
          | :tier2_rubric_escalated
          | :tier2_rubric_unavailable

  @type verdict :: %{
          decision: decision(),
          tier: tier(),
          needs_rubric: boolean(),
          reasons: [String.t()],
          facts: map(),
          jev: map() | nil,
          rubric: map() | nil
        }

  @doc "Returns the HTML marker used for sticky PR gate comments."
  @spec comment_marker() :: String.t()
  def comment_marker, do: @comment_marker

  @doc "Returns the default calibrated policy thresholds."
  @spec default_thresholds() :: keyword()
  def default_thresholds, do: @default_thresholds

  @doc """
  Computes the authoritative PR gate verdict from deterministic facts,
  optional Jev outcome, and optional Tier-2 rubric outcome.
  """
  @spec decide(
          map(),
          {:ok, map()} | {:error, term()} | :not_run | :disabled,
          map() | {:error, term()} | nil,
          keyword()
        ) ::
          verdict()
  def decide(facts, jev_outcome, rubric_outcome \\ nil, opts \\ []) when is_map(facts) do
    thresholds = Keyword.merge(@default_thresholds, opts)

    cond do
      Map.get(facts, :hard_hitl_reasons, []) != [] ->
        %{
          decision: :hitl_required,
          tier: :hard_hitl,
          needs_rubric: false,
          reasons: facts.hard_hitl_reasons,
          facts: facts,
          jev: unwrap_jev(jev_outcome),
          rubric: unwrap_rubric(rubric_outcome)
        }

      Map.get(facts, :fast_path_eligible?, false) ->
        reason = "fast_path:" <> to_string(facts.fast_path_reason)

        %{
          decision: :auto_merge,
          tier: :tier0_fast_path,
          needs_rubric: false,
          reasons: [reason],
          facts: facts,
          jev: unwrap_jev(jev_outcome),
          rubric: unwrap_rubric(rubric_outcome)
        }

      true ->
        decide_gray_zone(facts, jev_outcome, rubric_outcome, thresholds)
    end
  end

  @doc "Renders a Markdown summary suitable for sticky PR comments and step summaries."
  @spec render_markdown(verdict()) :: String.t()
  def render_markdown(verdict) when is_map(verdict) do
    facts = verdict.facts

    lines =
      [
        @comment_marker,
        "### PR Gate — **#{decision_badge(verdict.decision)}** (`#{verdict.tier}`)",
        "",
        "**Reasons:** " <> Enum.map_join(verdict.reasons, ", ", &"`#{&1}`"),
        "",
        "#### Deterministic Blast Radius",
        "| Metric | Value |",
        "|---|---|",
        "| Risk zones | #{format_zones(facts.zones)} |",
        "| Files changed (prod / test) | #{facts.file_count} (#{facts.prod_files_changed} / #{facts.test_files_changed}) |",
        "| Prod lines changed | #{facts.prod_lines_changed} |",
        "| Test lines deleted | #{facts.test_lines_deleted} |",
        "| Distinct prod contexts | #{facts.cross_context_count} |",
        "| AST reverse dependents (direct / transitive) | #{facts.direct_dependents_count} / #{facts.transitive_dependents_count} |",
        "| Diff evidence | #{format_diff_evidence(facts)} |"
      ]
      |> maybe_append_jev_section(verdict.jev)
      |> maybe_append_rubric_section(verdict.rubric)
      |> maybe_append_hitl_checklist(verdict)

    Enum.join(lines, "\n") <> "\n"
  end

  # -- Gray-zone evaluation --

  defp decide_gray_zone(facts, {:ok, jev}, rubric_outcome, thresholds) do
    escalations = jev_escalations(jev, thresholds)

    cond do
      escalations != [] ->
        %{
          decision: :hitl_required,
          tier: :jev_escalated,
          needs_rubric: false,
          reasons: maybe_prepend_incomplete(facts, escalations),
          facts: facts,
          jev: jev,
          rubric: unwrap_rubric(rubric_outcome)
        }

      not Map.get(facts, :diff_complete?, true) ->
        %{
          decision: :hitl_required,
          tier: :incomplete_diff_escalated,
          needs_rubric: false,
          reasons: ["incomplete_diff_evidence"],
          facts: facts,
          jev: jev,
          rubric: unwrap_rubric(rubric_outcome)
        }

      true ->
        decide_after_jev_clearance(facts, jev, rubric_outcome, thresholds)
    end
  end

  defp decide_gray_zone(facts, jev_outcome, rubric_outcome, _thresholds) do
    %{
      decision: :hitl_required,
      tier: :gray_zone_fail_closed,
      needs_rubric: false,
      reasons: [format_jev_unavailable(jev_outcome)],
      facts: facts,
      jev: nil,
      rubric: unwrap_rubric(rubric_outcome)
    }
  end

  defp decide_after_jev_clearance(facts, jev, rubric_outcome, thresholds) do
    rubric_triggers = rubric_triggers(facts, jev, thresholds)

    if rubric_triggers == [] do
      %{
        decision: :auto_merge,
        tier: :jev_cleared,
        needs_rubric: false,
        reasons: ["jev_cleared"],
        facts: facts,
        jev: jev,
        rubric: unwrap_rubric(rubric_outcome)
      }
    else
      evaluate_rubric(facts, jev, rubric_outcome, rubric_triggers, thresholds)
    end
  end

  defp evaluate_rubric(facts, jev, nil, rubric_triggers, _thresholds) do
    %{
      decision: :ai_rubric_then_auto,
      tier: :tier2_rubric_required,
      needs_rubric: true,
      reasons: rubric_triggers,
      facts: facts,
      jev: jev,
      rubric: nil
    }
  end

  defp evaluate_rubric(facts, jev, {:error, reason}, rubric_triggers, _thresholds) do
    %{
      decision: :hitl_required,
      tier: :tier2_rubric_unavailable,
      needs_rubric: false,
      reasons: [format_rubric_unavailable(reason) | rubric_triggers],
      facts: facts,
      jev: jev,
      rubric: nil
    }
  end

  defp evaluate_rubric(facts, jev, rubric, _triggers, thresholds) when is_map(rubric) do
    failures = rubric_failures(rubric, thresholds[:min_rubric_score])

    if failures == [] do
      %{
        decision: :auto_merge,
        tier: :tier2_rubric_cleared,
        needs_rubric: false,
        reasons: ["rubric_cleared"],
        facts: facts,
        jev: jev,
        rubric: rubric
      }
    else
      %{
        decision: :hitl_required,
        tier: :tier2_rubric_escalated,
        needs_rubric: false,
        reasons: failures,
        facts: facts,
        jev: jev,
        rubric: rubric
      }
    end
  end

  defp jev_escalations(jev, thresholds) do
    br = jev.blast_radius
    gate = jev.recommended_gate
    human_prob = Map.get(gate.probabilities, "human_review", 0.0)

    []
    |> add_if(
      br.score >= thresholds[:max_blast_radius_score],
      "jev_blast_radius_score=#{format_float(br.score)}>=#{thresholds[:max_blast_radius_score]}"
    )
    |> add_if(
      br.confidence < thresholds[:min_blast_radius_confidence],
      "jev_low_confidence=#{format_float(br.confidence)}<#{thresholds[:min_blast_radius_confidence]}"
    )
    |> add_if(
      jev.hidden_risk >= thresholds[:max_hidden_risk],
      "jev_hidden_risk=#{format_float(jev.hidden_risk)}>=#{thresholds[:max_hidden_risk]}"
    )
    |> add_if(
      jev.test_integrity_risk >= thresholds[:max_test_integrity_risk],
      "jev_test_integrity_risk=#{format_float(jev.test_integrity_risk)}>=#{thresholds[:max_test_integrity_risk]}"
    )
    |> add_if(
      jev.intent_mismatch >= thresholds[:max_intent_mismatch],
      "jev_intent_mismatch=#{format_float(jev.intent_mismatch)}>=#{thresholds[:max_intent_mismatch]}"
    )
    |> add_if(
      gate.choice == "human_review" or human_prob >= thresholds[:max_human_review_prob],
      "jev_recommended_human_review=#{format_float(human_prob)}"
    )
    |> Enum.reverse()
  end

  defp rubric_triggers(facts, jev, thresholds) do
    []
    |> add_if(
      jev.recommended_gate.choice == "ai_rubric_review",
      "jev_requested_ai_rubric"
    )
    |> add_if(
      jev.blast_radius.score >= thresholds[:rubric_blast_radius_score],
      "jev_moderate_blast_radius=#{format_float(jev.blast_radius.score)}"
    )
    |> add_if(:ai_and_datasets in Map.get(facts, :zones, []), "zone:ai_and_datasets")
    |> add_if(Map.get(facts, :lib_without_tests?, false), "lib_without_tests")
    |> Enum.reverse()
  end

  defp rubric_failures(rubric, min_score) do
    final_score = rubric_field(rubric, :final_score, "final_score", 0.0)
    penalties = rubric_field(rubric, :penalties_triggered, "penalties_triggered", [])
    scores = rubric_field(rubric, :scores, "scores", [])

    failed_criteria =
      Enum.filter(scores, fn row ->
        status = rubric_field(row, :status, "status", "")
        status == "fail"
      end)

    []
    |> add_if(
      not is_number(final_score) or final_score < min_score,
      "rubric_score=#{format_float(final_score)}<#{min_score}"
    )
    |> add_if(
      is_list(penalties) and penalties != [],
      "rubric_penalties_triggered=#{length(penalties)}"
    )
    |> add_if(
      failed_criteria != [],
      "rubric_failed_criteria=#{length(failed_criteria)}"
    )
    |> Enum.reverse()
  end

  defp rubric_field(map, atom_key, string_key, default) when is_map(map) do
    cond do
      Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
      Map.has_key?(map, string_key) -> Map.get(map, string_key)
      true -> default
    end
  end

  defp rubric_field(_other, _atom_key, _string_key, default), do: default

  defp unwrap_jev({:ok, jev}), do: jev
  defp unwrap_jev(_), do: nil

  defp unwrap_rubric(rubric) when is_map(rubric), do: rubric
  defp unwrap_rubric(_), do: nil

  defp format_jev_unavailable(:not_run), do: "jev_unavailable:not_run"
  defp format_jev_unavailable(:disabled), do: "jev_unavailable:disabled"
  defp format_jev_unavailable({:error, {:http, status}}), do: "jev_unavailable:http_#{status}"
  defp format_jev_unavailable({:error, reason}), do: "jev_unavailable:#{inspect(reason)}"

  defp format_rubric_unavailable(reason) when is_binary(reason) and reason != "",
    do: "rubric_unavailable:#{reason}"

  defp format_rubric_unavailable(reason), do: "rubric_unavailable:#{inspect(reason)}"

  defp add_if(list, true, item), do: [item | list]
  defp add_if(list, false, _item), do: list

  defp maybe_prepend_incomplete(%{diff_complete?: false}, escalations),
    do: ["incomplete_diff_evidence" | escalations]

  defp maybe_prepend_incomplete(_facts, escalations), do: escalations

  # -- Markdown rendering helpers --

  defp decision_badge(:auto_merge), do: "AUTO-MERGE ELIGIBLE"
  defp decision_badge(:ai_rubric_then_auto), do: "TIER-2 RUBRIC REQUIRED"
  defp decision_badge(:hitl_required), do: "HUMAN REVIEW REQUIRED"

  defp format_zones([]), do: "_none_"
  defp format_zones(zones), do: Enum.map_join(zones, ", ", &"`#{&1}`")

  defp format_diff_evidence(%{diff_complete?: true}), do: "Complete"

  defp format_diff_evidence(%{diff_complete?: false} = facts) do
    omitted = Map.get(facts, :diff_omitted_files, [])

    if omitted == [] do
      "Incomplete / truncated"
    else
      preview = omitted |> Enum.take(4) |> Enum.join(", ")
      "Incomplete (omitted/clipped: `#{preview}`)"
    end
  end

  defp format_diff_evidence(_facts), do: "Complete"

  defp maybe_append_jev_section(lines, nil), do: lines

  defp maybe_append_jev_section(lines, jev) do
    human_prob = Map.get(jev.recommended_gate.probabilities, "human_review", 0.0)

    lines ++
      [
        "",
        "#### TypeSafe Jev Assessment (`#{jev.model}`)",
        "| Signal | Value |",
        "|---|---|",
        "| `blast_radius` score / confidence | #{format_float(jev.blast_radius.score)} / #{format_float(jev.blast_radius.confidence)} |",
        "| `hidden_risk` probability | #{format_float(jev.hidden_risk)} |",
        "| `test_integrity_risk` probability | #{format_float(jev.test_integrity_risk)} |",
        "| `intent_mismatch` probability | #{format_float(jev.intent_mismatch)} |",
        "| `recommended_gate` (p human_review) | `#{jev.recommended_gate.choice}` (#{format_float(human_prob)}) |"
      ]
  end

  defp maybe_append_rubric_section(lines, nil), do: lines

  defp maybe_append_rubric_section(lines, rubric) do
    score = rubric_field(rubric, :final_score, "final_score", 0.0)
    penalties = rubric_field(rubric, :penalties_triggered, "penalties_triggered", [])

    lines ++
      [
        "",
        "#### Tier-2 Rubric Outcome",
        "- **Final score:** #{format_float(score)} · **Penalties triggered:** #{length(penalties)}"
      ]
  end

  defp maybe_append_hitl_checklist(lines, %{decision: :hitl_required} = verdict) do
    impacted = verdict.facts.impacted_modules |> Enum.take(10)

    checklist = [
      "",
      "#### Human Reviewer Focus",
      "- Verify triggered reasons: " <> Enum.map_join(verdict.reasons, ", ", &"`#{&1}`"),
      "- Approve the `pr-hitl-approval` GitHub Actions environment deployment once satisfied."
    ]

    extra =
      if impacted != [] do
        ["- Sample impacted AST dependents: " <> Enum.map_join(impacted, ", ", &"`#{&1}`")]
      else
        []
      end

    lines ++ checklist ++ extra
  end

  defp maybe_append_hitl_checklist(lines, _verdict), do: lines

  defp format_float(num) when is_number(num),
    do: :erlang.float_to_binary(num * 1.0, decimals: 2)

  defp format_float(other), do: inspect(other)
end
