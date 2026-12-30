# ZaimuTomo

Run `mix precommit` before finishing (compiles with `--warnings-as-errors`, unlocks unused deps, formats, runs `mix credo --strict`, and runs ExUnit including `RepoInvariantsTest`).

## Git & release conventions

- Conventional commits (`feat:`, `fix:`, `refactor:`, `docs:`, `test:`, `chore:`) with WHY in the body and a final `Tests: <cmd>` line.
- Never hand-edit `version` in `mix.exs`, `.release-please-manifest.json`, or `CHANGELOG.md` (managed by release-please).
- Work on feature branches (`feat/<slug>`, `fix/<slug>`). Rebase onto `origin/main` rather than merging `main`.
- Split PRs by risk zone: isolate hard-HITL changes (migrations, auth/router, ledger/state machines, deploy/runtime, safety-net/test-infra) in small dedicated PRs, and stack low-risk UI, parser, dataset, or test follow-ups (under 400 prod lines / 10 prod files / 3 contexts) on top so PR Gate can auto-clear them.
