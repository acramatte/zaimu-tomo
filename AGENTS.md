# ZaimuTomo

Run `mix precommit` before finishing (compiles with `--warnings-as-errors`, unlocks unused deps, formats, runs `mix credo --strict`, and runs ExUnit including `RepoInvariantsTest`).

## Git & release conventions

- Conventional commits (`feat:`, `fix:`, `refactor:`, `docs:`, `test:`, `chore:`) with WHY in the body and a final `Tests: <cmd>` line.
- Never hand-edit `version` in `mix.exs`, `.release-please-manifest.json`, or `CHANGELOG.md` (managed by release-please).
- Work on feature branches (`feat/<slug>`, `fix/<slug>`). Rebase onto `origin/main` rather than merging `main`.
