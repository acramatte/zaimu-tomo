# Operations runbook

Day-2 tasks for the production deployment described in
[deployment.md](deployment.md). Commands assume the Kamal secrets are exported
(`set -a; source .kamal/secrets; set +a`).

## Quick reference

| Task | Command |
|---|---|
| Remote IEx console | `kamal console` |
| Run migrations | `kamal migrate` |
| Roll back one migration | `kamal db_rollback` |
| App logs | `kamal app logs -f` |
| Find stuck documents (dry run) | `kamal recover_stuck_documents` |
| Re-enqueue stuck documents | `kamal app exec "bin/zaimu_tomo eval 'ZaimuTomo.Release.recover_stuck_documents!(confirm: true)'"` |
| Verify every stored object exists | `kamal verify_storage` |
| Build canonical dataset (to S3) | `kamal app exec "bin/zaimu_tomo eval 'ZaimuTomo.Release.build_dataset!(version: \"v001\", output_dir: nil, upload_s3: true, enrich_langfuse: true)'"` |
| Export task datasets (S3 → S3) | `kamal app exec "bin/zaimu_tomo eval 'ZaimuTomo.Release.export_dataset!(from_s3: true, version: \"v001\", output_dir: nil, upload_s3: true)'"` |
| Publish eval slice to Langfuse | `kamal app exec "bin/zaimu_tomo eval 'ZaimuTomo.Release.publish_dataset_to_langfuse!(s3_key: \"datasets/v001/exports/eval/challenge.jsonl\", dataset: \"invoice-eval-challenge-v001\", task: \"extraction\")'"` |

Locally, the equivalents are `mix ecto.migrate`, `mix zaimu_tomo.recover_stuck_documents [--confirm]`, `mix zaimu_tomo.verify_storage`, `mix zaimu_tomo.dataset.build`, `mix zaimu_tomo.dataset.export`, and `mix zaimu_tomo.dataset.publish_langfuse`.

## Telemetry dashboard

Phoenix LiveDashboard is available in production at `/admin/dashboard` for
signed-in accounts listed in `ADMIN_EMAILS` (configured in `.kamal/secrets`;
fails closed when unset). Admin accounts also see a **System → Telemetry** link
in the sidebar.

- **Metrics:** grouped into **Phoenix**, **Database**, **Oban**, **Pipeline**
  (OCR, LLM, object storage, statement reconciliation workload, and stuck
  documents), **Host** (VPS CPU load, RAM usage, and root `/` disk usage via
  `:os_mon`), and **VM**. An in-memory ring buffer (`MetricsHistory`) keeps the
  last 150 datapoints per metric series (`{metric, label}`) so charts are
  pre-populated on load; history resets when the container restarts.
- **OS Data:** powered by Erlang/OTP `:os_mon` for live host VPS CPU load
  averages, RAM/swap breakdown, and mounted filesystem usage (reads `/proc` and
  `df` inside Docker, reflecting the host VPS rather than container-only limits).
- **Ecto Stats:** powered by `ecto_psql_extras` for inspecting PostgreSQL cache
  hit ratios, locks, indexes, table sizes, and bloat (slow-query views such as
  `outliers` and `calls` require `pg_stat_statements`, which is not currently
  preloaded on the Postgres accessory).
- **Request Logger:** streams live per-request logs without restarting the app.

## Document processing

### Watching jobs

OCR (`DocumentProcessing.OCRJob`) and verification (`DocumentProcessing.VerificationJob`) run on the Oban `documents` queue, statement extraction (`Statements.ExtractJob`) runs on the `statements` queue, and TypeSafe shadow runs on the `typesafe` queue.

Inspect, retry, cancel, or pause queues in the browser via **Oban Web** at `/admin/oban` (linked as **System → Jobs** in the sidebar for accounts in `ADMIN_EMAILS`). For CLI access, you can also query jobs directly from `kamal console`:

```elixir
import Ecto.Query
ZaimuTomo.Repo.all(from j in Oban.Job, where: j.state in ~w(available scheduled executing retryable),
  select: {j.id, j.queue, j.state, j.attempt, j.args})
```

Failed attempts are logged by `ZaimuTomo.ObanFailureLogger` as body-free
summaries (`[Oban]`). Terminal failures log `[OCR] Processing failed for document …`
(and `[Statements]` for statement extraction failures).
`oban_jobs.errors` holds the same bounded summaries, never OCR text.
An OCR job's `meta.trigger` is `manual_retry` when a user started it with
Retry processing and `upload` otherwise. Its `meta.last_error` is the failure
code of the last failed attempt, such as `ocr_upload_failed:http_503`,
`job_timeout`, or `unclassified` for a raise or crash.

### Stuck documents

A document is *stuck* when it has no extraction row and no live OCR job (for
example, its failed row could not be written, or an operator cancelled its
running job). Users can retry stuck and failed documents from the UI. To sweep
them in bulk:

1. Dry run: `kamal recover_stuck_documents` lists the stuck documents per user.
2. Enqueue: `kamal app exec "bin/zaimu_tomo eval 'ZaimuTomo.Release.recover_stuck_documents!(confirm: true)'"`
   (inside the container, `CONFIRM=true bin/recover_stuck_documents` does the same). This is idempotent, because Oban uniqueness prevents a second live job per document.

### Throttling

If the LLM provider rate-limits, set a lower `OBAN_DOCUMENTS_CONCURRENCY` (default 2), `OBAN_STATEMENTS_CONCURRENCY` (default 1), or `TYPESAFE_MAX_CONCURRENCY` (default 2) under `env.clear` in `config/deploy.yml` and redeploy. Locally, set `OBAN_DOCUMENTS_CONCURRENCY=1` and `OBAN_STATEMENTS_CONCURRENCY=1` with a single-NPU FastFlowLM backend.

## Backups and restore

Data lives in two places that must be backed up **together and in order**:
RustFS objects first, then the PostgreSQL dump. Objects are created before rows
are inserted, and rows are deleted before objects. So an object export that is
older than the DB dump can contain only harmless orphan objects, never missing
ones.

Nightly, while document writes are quiet:

1. Export the bucket through the S3 API with `rclone copy --checksum --immutable` to a **new date-stamped path** on off-host storage, then `rclone check --checksum`. Use an rclone S3 remote with `provider = Other` and `force_path_style = true`, a read-only credential, and the RustFS region. Don't snapshot RustFS's `/data` directory while it is live.
2. `pg_dump` the production database to off-host storage.
3. Run `kamal verify_storage`.

Restore (also used for periodic restore drills on a scratch environment):
restore the object export first, then the Postgres dump, then run `bin/verify_storage`.
It must report zero missing and zero failed.

Restore the full dump, schema and data together: it loads rows before it
creates triggers. A data-only load into a schema that already has the
`review_decisions`, `journal_entries`, `extracted_content`, and `statements` triggers is
refused for every decided review ("review decision cannot start as approved"),
every posted entry ("journal entry cannot start as posted"), every verified
extraction ("verification cannot start as verified"), and every extracted or
failed statement ("statement cannot start with extracted_at or failure_code set"). If a data-only load is unavoidable, dump
with `pg_dump --data-only --disable-triggers` and load as a superuser.

Backup credentials and destinations are not kept in the repository.

## One-off migrations

The document fingerprint backfill and the legacy booking backfill brought data
written by earlier releases up to the current schema. Both ran on the production
deployment and were then removed from the code. A deployment that starts from
the current release has no such data, because uploads are fingerprinted when
they are stored and every entry is booked when it is posted. To run either one
again, for example after restoring a backup taken before they ran, use release
`v0.3.0` or earlier.

### Legacy upload volume

Before August 2026, document bytes lived in `priv/uploads` on a Docker volume
(`zaimu_tomo_uploads`). The migration release copied them to RustFS with
`bin/migrate_to_s3` (HEAD first, upload only missing objects, never overwrite or
delete) and verified them with `bin/verify_storage`. The volume mount in
`config/deploy.yml` and the directory in the `Dockerfile` remain until a restore
check is recorded. After that, remove both in a cleanup release and update
[architecture.md §11](architecture.md#11-risks-and-technical-debt).

## Database access

The Postgres accessory's host port listens only on loopback. Use an SSH tunnel
from the operator machine, or `kamal accessory exec db "psql -U zaimu_tomo zaimu_tomo_prod"`.
