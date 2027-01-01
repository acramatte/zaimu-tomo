# ZaimuTomo Architecture & Decisions

> **Human-facing overview.** Code, `@moduledoc`s, migrations/triggers, `config/runtime.exs`, `config/deploy.yml`, Credo checks (`credo/checks/`), and `RepoInvariantsTest` are the source of truth for modules, fields, routes, state machines, and env vars. This file records only what code cannot express: **environmental constraints, rejected alternatives, open intentional debt, and non-scriptable ops caveats**.

## System Context & External Constraints

```mermaid
flowchart LR
    user(["User<br/>browser over WireGuard VPN"])
    zt["ZaimuTomo<br/>Phoenix release (Kamal 2)"]
    pg[("PostgreSQL 18<br/>Kamal accessory, loopback only")]
    s3[("RustFS S3<br/>Kamal accessory, no host port")]
    mistral["Mistral<br/>Document OCR API"]
    llm["LLM backends<br/>Nous Research (prod)<br/>FastFlowLM / Ollama / Mistral"]
    typesafe["TypeSafe Jev<br/>optional shadow verifier"]
    langfuse["Langfuse<br/>optional prompts + traces"]

    user -->|nginx VPN interface → kamal-proxy| zt
    zt --> pg
    zt -->|signed S3 requests| s3
    zt -->|document file| mistral
    zt -->|OCR markdown| llm
    zt -->|OCR markdown + fields| typesafe
    zt -->|prompts, OTel spans, scores| langfuse
```

- **Private-by-default single VPS:** One OTP release, Postgres, and RustFS on one host via Kamal 2. Nothing is exposed on the public internet except key-only SSH.
- **Host coexistence:** Pre-existing `nginx` owns port 80 on the VPN interface and forwards WebSockets/HTTP to `kamal-proxy` on `KAMAL_PROXY_BIND_IP`. `force_ssl` is intentionally off behind WireGuard. Watchtower runs on the VPS for other containers, so every Kamal container must keep `com.centurylinklabs.watchtower.enable=false` (enforced by `RepoInvariantsTest`).
- **Core goals:** (1) Correct books (AI output is a proposal; nothing enters the books without human approval/amendment), (2) No lost work (uploads enqueue durable Oban jobs atomically), (3) Privacy (bytes stay self-hosted; financial text stays out of `oban_jobs`, logs, and error summaries), (4) Swappable AI via env vars only.

## Active Architectural Decisions (Tradeoffs & Rejected Alternatives)

| Decision | Tradeoff / What Was Rejected |
|---|---|
| **Phoenix LiveView monolith + Oban OSS in Postgres** | Avoids microservices and a separate Redis/RabbitMQ broker at personal scale; accepts single-host DR via off-host backups. |
| **Transactional upload + append-only `extracted_content`** | Document/statement row and Oban job insert in one `Ecto.Multi` so uploads never lose their job; retries append new rows instead of mutating history. |
| **Single-writer state machines guarded by Postgres triggers** | Application-only guards allowed raw SQL/stale reads to corrupt statuses; DB triggers enforce transitions across all SQL writers (with `SingleStatusWriter` and `RepoInvariantsTest` adding static Elixir-side guardrails), at the cost of requiring `--disable-triggers` on data-only restores. |
| **Separate `VerificationJob` & fail-open TypeSafe shadow** | Keeping verification inside `OCRJob` forced full OCR reruns on verifier timeouts. `verification_failed` always requires human review (never treated as a pass). TypeSafe runs asynchronously in shadow mode to gather comparison data without gating bookings. |
| **Default shadow decision backend: TypeSafe `jev-1.16.0` @ `0.80`** | Chosen over `cloudflare/clef-2` (which lost accuracy on multilingual European invoices and `DecisionSpec v3` `issuer`-with-address rules at higher per-invoice cost) and `google/gemini-decision-2` (similar accuracy, higher cost, no LTSafe pin). `jev-1.16.0` carries a 24-month LTSafe support window; its `0.80` default threshold reflects its sharp bimodal score scale (true errors cluster near `1.0`, while lower thresholds mainly add clean-doc noise). Switching back requires setting `AI_DECISION_BACKEND=cloudflare` explicitly (legacy model-only Cloudflare overrides fail loudly at boot). |
| **Single invoice page (`/documents/:id`) books in one txn** | Splitting review, amend, and booking across 3 screens lost context. Checking, duplicate gate (`pg_advisory_xact_lock`), booking, and audit logging now commit or roll back atomically. |
| **Posting-time SHA-256 snapshot on `journal_entries`** | A DB unique constraint cannot span document → extraction → review → entry, so `content_sha256` is copied immutably onto the entry; legitimate file reuse (QR-bills) requires explicit logged confirmation. |
| **Explicit per-role LLM backend + model, no fallback** | Misconfiguration fails loudly instead of silently switching models or leaking data to a cloud fallback. |
| **Statements as separate aggregate, one LLM call per page** | Reusing `documents` with a `kind` flag would branch every invoice review invariant. Per-page extraction bounds output token budget by the densest page; `opening + sum(lines) = closing` verifies the read. Balances are from the holder's side (card debt is negative). |
| **Manual `income_records` separate from `journal_entries`; compulsory charges tagged by `mandatory_kind`** | Disposable income (gross − social contributions − taxes − basic LAMal) needs an income side the invoice-only books lacked. Income rows carrying a direction flag on `journal_entries` was rejected: entries are born from invoice review and guarded by the duplicate gate and state-machine triggers, none of which fit a payslip. Matching free-text categories ("Insurance") to find taxes and LAMal was rejected as fragile; a closed `mandatory_kind` set at booking is final like the rest of the booking, so retagging an older entry needs its own audited revision. |
| **Payslips as a statements-style aggregate, counted only once confirmed** | Uploading a payslip as a `documents` row was rejected: it would enter the invoice inbox and could be posted as an expense. Payslips copy statements (fingerprinted upload + `ExtractJob` in one txn, single writer of the read facts, derived status, trigger guards) but run on the `documents` queue as one OCR + one extractor call. Unlike statement lines, the figures feed a total, so they never count directly: the user reviews them in the Income form, and saving creates an `income_records` row linked by `payslip_id`. A read whose gross − contributions − tax at source differs from net paid is flagged and may be read again, never refused, because allowances and refunds legitimately move net pay. |
| **Disposable-income `spending_plans` & optional `category_budgets`** | Classic mandatory per-category monthly caps were rejected: invoice-only books under-report uninvoiced everyday spending, unposted statement lines stay on statements, and lumpy annual bills distort single months. One `spending_plans` row per user sets optional `%` targets on disposable income (savings target, wants guardrail using existing `journal_entries.need_or_want`). Optional `category_budgets` ceilings (monthly or annual YTD) match free-text `journal_entries.category` via `lower(btrim(category))` and display in `user.base_currency` without inventing a rigid categories table. |
| **On-read statement reconciliation (`Statements.reconcile/2`)** | Rejected persisted `statement_matches` rows + refresh jobs (extra write-path complexity and machine-vs-human row triggers) in favor of computing global amount-group matches on read. Accepts read cost scaling with lines per amount group until personal scale requires bounding or persistence. |
| **In-monolith JSONL dataset pipeline (`ZaimuTomo.Datasets`)** | Zero external orchestrators or Parquet NIFs; Postgres + S3 is primary truth (Langfuse enrichment optional), with issuer/fingerprint connected-component splits and `extracted_faithful` separated from `booked_values`. |
| **Fail-closed `/admin/{dashboard,oban}` via `ADMIN_EMAILS`** | LiveDashboard + `:os_mon` + in-memory `MetricsHistory` + Oban Web give zero-container observability without a user-roles migration; `ObanWebResolver` strips `%User{}` to `%{id, email}` before session serialization. |
| **Dialyzer nightly advisory with `flags: [:no_opaque]`** | OTP 28 flags every `Ecto.Multi` call due to Erlang's opaque `:sets`; disabling `:no_opaque` beats per-pipeline ignore entries or rewriting `Ecto.Multi`. |
| **`release-please` (`release-type: elixir`) over `git-cliff`** | Commits are already conventional; bot-maintained release PRs keep `mix.exs` version (displayed in the sidebar) and `CHANGELOG.md` in git without manual edits. |

## Intentional Open Debt

- **Legacy `zaimu_tomo_uploads` volume:** Kept mounted in `config/deploy.yml` and `Dockerfile` until a production restore drill is recorded.
- **No production mailer:** `config/runtime.exs` configures no prod Swoosh adapter, so magic-link/confirmation emails do not deliver in prod.
- **No posted-entry reversal (storno) & no manual statement match override:** Posted entries are intentionally immutable; reversal entries and manual statement-line overrides are deferred until needed.
- **`pg_stat_statements` disabled:** Postgres accessory does not preload it, so LiveDashboard Ecto Stats slow-query views are unavailable.
- **Shared S3 root credential:** App `S3_SECRET_ACCESS_KEY` currently shares `RUSTFS_SECRET_KEY`.
- **Test-only `hackney` / `uniq` overrides:** Remove once Testcontainers releases Hackney 4 support and loosens its `uniq` pin.

## Non-Scriptable Production Ops Caveats

Repeatable production workflows live as executable tooling (`config/deploy.yml` aliases, `scripts/prod-rclone`, `scripts/prod-build-dataset`, `scripts/prod-backup`). Keep these non-scriptable caveats in mind:

1. **New host / RustFS bucket creation:** Create `S3_BUCKET` with **versioning and Object Lock enabled** at creation time — Object Lock cannot be added retroactively. Configure host `nginx` on the WireGuard interface with WebSocket upgrade headers for LiveView.
2. **Database restores:** Restore RustFS objects **first**, then the **full** `pg_dump` (schema + data together, which loads rows before creating triggers), then run `kamal verify_storage` (must report 0 missing). A data-only load into an existing schema will be rejected by the state-machine triggers unless dumped with `pg_dump --data-only --disable-triggers` and loaded as a superuser.
3. **Zero-downtime deploys:** Kamal runs `kamal migrate` *after* the new container boots, so keep migrations backward-compatible with the previous release (additive first, destructive later).
4. **Release automation:** GitHub repository setting *Settings → Actions → General → Allow GitHub Actions to create and approve pull requests* must remain enabled for `release-please`. Release PRs opened with `GITHUB_TOKEN` do not trigger CI automatically.
