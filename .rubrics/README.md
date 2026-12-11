# PR Review Rubrics

Path-matched, domain-specific grading rubrics used by an independent LLM critic
to review pull requests alongside deterministic CI (`mix precommit`,
`mix credo --strict`, `git diff --check`).

## How the two-layer model works

1. **Repo rubrics (`.rubrics/*.yaml`)** — versioned pure-data semantic invariants
   derived from `ARCHITECTURE.md` and real bug classes caught in past PR reviews.
   Only files whose `paths:` globs match the PR's changed files are activated,
   keeping every review focused on domain judgment rather than mechanics already
   enforced by Credo (`ZT001`–`ZT007`) and `RepoInvariantsTest`.
2. **Optional pre-code task rubric** — written from the issue/plan *before*
   implementation (never generated from the finished diff to avoid self-grading).
   Include a fenced ```` ```yaml rubric ```` block in the PR description or pass
   `--task-rubric path/to/task.yaml` locally:

   ````markdown
   ```yaml rubric
   name: task_override
   criteria:
     - id: acceptance_check
       weight: 0.25
       inspect: [diff, raw_logs]
       check: Describe the task-specific requirement to verify.
   penalties:
     - id: slop_workaround
       penalty: -0.20
       check: Describe the specific shortcut or failure mode to penalize.
   ```
   ````

## Local usage

Validate all rubric YAML files (also verified automatically by `mix test` /
`test/zaimu_tomo/rubrics_test.exs`):

```sh
MIX_ENV=test mix zaimu_tomo.rubric_review --validate-only
```

Preview which rubrics match a branch diff and render the critic prompt (no API
key required — useful for piping into any local coding/review agent):

```sh
MIX_ENV=test mix zaimu_tomo.rubric_review \
  --base origin/main --head HEAD --dry-run \
  --render-prompt /tmp/critic_prompt.md
```

Run a live review against any OpenAI-compatible chat-completions endpoint:

```sh
RUBRIC_LLM_BASE_URL="https://generativelanguage.googleapis.com/v1beta/openai" \
RUBRIC_LLM_MODEL="..." \
RUBRIC_LLM_API_KEY="..." \
MIX_ENV=test mix zaimu_tomo.rubric_review \
  --base origin/main --head HEAD \
  --output-json /tmp/rubric_result.json \
  --output-md /tmp/review.md
```

## CI setup (`.github/workflows/pr-gate.yml` Tier 2)

- **Schema validation** runs automatically inside `ci.yml` (`mix test` →
  `ZaimuTomo.RubricsTest`), with zero extra jobs or runtimes.
- **Tier-2 PR Gate escalation** runs inside [pr-gate.yml](../.github/workflows/pr-gate.yml)
  via trusted `workflow_run` (evaluating PR diffs from default-branch code;
  advisory while `PR_GATE_MODE` defaults to `shadow`, enforcing when
  `PR_GATE_MODE=enforce`) only when TypeSafe Jev clears a gray-zone PR that
  requires semantic confirmation (`ai_and_datasets` changes,
  `blast_radius.score >= 0.75`, `lib/` changes without tests, or Jev
  recommending `ai_rubric_review`).
- Promotion from Tier 2 to `:auto_merge` requires `final_score >= 0.90`, `0`
  triggered penalties, and `0` failed criteria; otherwise PR Gate routes to
  `environment: pr-hitl-approval`.
- Configure these GitHub Actions secrets/variables to enable live Tier-2 evaluation:
  - Secret: `RUBRIC_LLM_API_KEY` (use a dedicated CI-only key with a hard spend cap)
  - Variables (recommended): `RUBRIC_LLM_BASE_URL`, `RUBRIC_LLM_MODEL`, `RUBRIC_LLM_MAX_DIFF_CHARS` (default `48000`), `RUBRIC_LLM_MAX_OUTPUT_TOKENS` (default `2048`)
- CI Tier-2 intentionally omits `--pr-body-file` so untrusted PR descriptions cannot inject rubric criteria; locally, task rubrics are strictly additive (they can never overwrite repo criteria/penalties or dilute repo scores).
- When `RUBRIC_LLM_API_KEY` is unset, or if the critic errors / hits a spend cap, `pr-gate.yml` fails closed to `tier2_rubric_unavailable` (human review via `pr-hitl-approval`) rather than crashing the gate.

## Keeping rubrics high-signal (the ratchet)

- **Promote mechanical checks to deterministic tooling first** (tests, Ecto
  constraints/triggers, Credo). Keep LLM rubrics for semantic/architectural
  judgment calls.
- Whenever a human or reviewing agent catches a subtle bug class that passed CI,
  add **one concise criterion or penalty** to the relevant `.rubrics/*.yaml` file.
- Every deduction requires exact `file:line` or log evidence.
