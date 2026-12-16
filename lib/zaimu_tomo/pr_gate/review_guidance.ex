defmodule ZaimuTomo.PrGate.ReviewGuidance do
  @moduledoc """
  Deterministic reviewer guidance for PR Gate comments.

  Explains each triggered hard review zone from the `zones_by_file` facts, lists
  the triggering paths with a label derived from the matched zone rule, gives a
  short per-zone checklist, and states the next step for the gate mode. It adds
  no inference and never changes the verdict.
  """

  @max_files_per_zone 5
  @max_text_length 160
  @approval_environment "pr-hitl-approval"

  # One entry per `BlastRadius.hard_hitl_zones/0` zone: {title, why, checklist}.
  @zones %{
    safety_net:
      {"Safety net",
       "these files define the checks that guard every future PR, so a mistake could quietly weaken those safeguards.",
       [
         "Do the protections that changed still run, and still fail when they should?",
         "If a check moved or was replaced, does the replacement still surface failures to someone who will act on them?",
         "Do test edits reflect an intended policy change rather than a loosened assertion?"
       ]},
    database_schema:
      {"Database schema",
       "migrations change stored production data and are hard to undo once deployed.",
       [
         "Is the migration safe for existing rows and for the running app during deploy?",
         "Is it reversible, or explicitly marked forward-only with a reason?",
         "Do seed changes avoid assumptions about production data?"
       ]},
    auth_and_security:
      {"Authentication and access",
       "a mistake here can bypass sign-in or expose another user's data.",
       [
         "Are routes and queries still scoped to the signed-in user?",
         "Are session, token, and password handling unchanged or deliberately hardened?"
       ]},
    deploy_and_runtime:
      {"Deploy and runtime",
       "these files change how the service is built, configured, and run, and CI exercises little of that.",
       [
         "Does the change work with production configuration, not only dev and test?",
         "Are secrets still read from the environment rather than committed?",
         "Is there a clear way to roll back?"
       ]},
    ledger_and_state_machines:
      {"Ledger and state machines",
       "this code records money, documents, and lifecycle decisions, so a bug can corrupt history rather than just a page.",
       [
         "Do posted entries stay balanced and immutable?",
         "Are state transitions still limited to their allowed source states?",
         "Is stored data for existing records kept intact?"
       ]},
    test_infra:
      {"Test infrastructure",
       "shared test setup affects every test, so a change here can make the suite pass without testing anything.",
       [
         "Do tests still exercise real code paths and fail on broken behavior?",
         "Are isolation and config pins (sandbox, external services) preserved?"
       ]}
  }

  @doc "Returns the zones that have reviewer guidance."
  @spec zones() :: [atom()]
  def zones, do: Map.keys(@zones)

  @doc """
  Renders the human-review section for a `:hitl_required` verdict.

  `mode` is `:shadow` (advisory, nothing to approve) or `:enforce` (the
  `#{@approval_environment}` environment approval gates the merge).
  """
  @spec render(map(), :shadow | :enforce) :: [String.t()]
  def render(%{facts: facts, reasons: reasons}, mode) when mode in [:shadow, :enforce] do
    zone_blocks = Enum.flat_map(facts.hard_hitl_zones, &zone_block(&1, facts.zones_by_file))
    other = Enum.reject(reasons, &String.starts_with?(&1, "hard_hitl_zones:"))
    imp = Enum.take(facts.impacted_modules, 10)

    other_line =
      if other != [],
        do: ["- Verify triggered reasons: " <> Enum.map_join(other, ", ", &code/1)],
        else: []

    imp_line =
      if imp != [],
        do: ["- Sample impacted AST dependents: " <> Enum.map_join(imp, ", ", &code/1)],
        else: []

    # A paragraph keeps these bullets from merging into the last zone checklist.
    footer =
      case {zone_blocks, other_line ++ imp_line} do
        {_, []} -> []
        {[], lines} -> lines
        {_, lines} -> ["", "Other signals:"] ++ lines
      end

    ["", "#### Human Reviewer Focus"] ++
      zone_blocks ++ footer ++ ["", "#### Next step"] ++ next_step(mode)
  end

  @doc "Renders untrusted text as a single-line, length-bounded GitHub Markdown code span."
  @spec code(term()) :: String.t()
  def code(text) do
    s =
      text
      |> to_string()
      |> String.replace_invalid("\u{FFFD}")
      |> String.replace(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u, "\u{FFFD}")
      |> truncate()

    longest =
      ~r/`+/ |> Regex.scan(s) |> Enum.map(fn [run] -> byte_size(run) end) |> Enum.max(fn -> 0 end)

    fence = String.duplicate("`", longest + 1)
    pad = if String.starts_with?(s, "`") or String.ends_with?(s, "`"), do: " ", else: ""
    fence <> pad <> s <> pad <> fence
  end

  defp zone_block(zone, zones_by_file) do
    {title, why, checklist} = Map.fetch!(@zones, zone)

    paths =
      for {path, ^zone} <- zones_by_file, do: path

    paths = Enum.sort(paths)
    {shown, hidden} = Enum.split(paths, @max_files_per_zone)

    more =
      if hidden == [], do: [], else: ["- …and #{length(hidden)} more"]

    ["", "**#{title}** — #{why}", "", "Triggered by:"] ++
      Enum.map(shown, &"- #{code(&1)} — #{file_label(&1, zone)}") ++
      more ++ ["", "Check:"] ++ Enum.map(checklist, &"- #{&1}")
  end

  # Labels restate which zone rule matched the path; they never guess intent.
  defp file_label(".github/workflows/" <> _, :safety_net), do: "CI workflow"
  defp file_label(".github/" <> _, :safety_net), do: "GitHub repository configuration"
  defp file_label("test/" <> _, :safety_net), do: "repository invariant test"
  defp file_label("credo/" <> _, :safety_net), do: "custom Credo check"
  defp file_label(".credo.exs", :safety_net), do: "Credo configuration"
  defp file_label(".formatter.exs", :safety_net), do: "formatter configuration"
  defp file_label(".dialyzer_ignore.exs", :safety_net), do: "Dialyzer ignore list"
  defp file_label(".gitignore", :safety_net), do: "Git ignore rules"
  defp file_label(".rubrics/" <> _, :safety_net), do: "Tier-2 review rubric"
  defp file_label("lib/zaimu_tomo/rubrics" <> _, :safety_net), do: "Tier-2 rubric critic"

  defp file_label("lib/mix/tasks/zaimu_tomo.rubric_review" <> _, :safety_net),
    do: "Tier-2 rubric critic"

  defp file_label("lib/zaimu_tomo/pr_gate" <> _, :safety_net), do: "PR Gate evaluator"
  defp file_label("lib/mix/tasks/zaimu_tomo.pr_gate" <> _, :safety_net), do: "PR Gate evaluator"
  defp file_label(_, :safety_net), do: "safety-net file"
  defp file_label("priv/repo/migrations/" <> _, :database_schema), do: "database migration"
  defp file_label(_, :database_schema), do: "database seeds"
  defp file_label(_, :auth_and_security), do: "authentication or access control"
  defp file_label(_, :deploy_and_runtime), do: "deploy or runtime file"
  defp file_label(_, :ledger_and_state_machines), do: "ledger, storage, or state-machine code"
  defp file_label(_, :test_infra), do: "shared test setup"

  defp next_step(:shadow),
    do: [
      "Shadow mode: human review is recommended, not required. There is nothing to approve, " <>
        "and the `PR Gate` status does not block merging."
    ]

  defp next_step(:enforce),
    do: [
      "Merging is blocked until a required reviewer approves this PR Gate run:",
      "1. Open the **Details** link of the `PR Gate` check to reach the workflow run.",
      "2. Click **Review deployments**.",
      "3. Select **#{@approval_environment}**, optionally add a comment, then click " <>
        "**Approve and deploy**, or **Reject** to keep the PR blocked.",
      "",
      "Approving records your review on the run and lets the `PR Gate` check pass; " <>
        "it does not deploy or ship any code."
    ]

  defp truncate(s) do
    if String.length(s) > @max_text_length,
      do: String.slice(s, 0, @max_text_length - 1) <> "…",
      else: s
  end
end
