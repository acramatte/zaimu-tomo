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
| Backfill document fingerprints | `kamal backfill_document_fingerprints` |
| Complete legacy bookings (dry run) | `kamal app exec "bin/zaimu_tomo eval 'ZaimuTomo.Release.backfill_legacy_bookings!()'"` |
| Complete legacy bookings (apply) | `kamal app exec "bin/zaimu_tomo eval 'ZaimuTomo.Release.backfill_legacy_bookings!(confirm: true)'"` |
| Build canonical dataset (to S3) | `kamal app exec "bin/zaimu_tomo eval 'ZaimuTomo.Release.build_dataset!(version: \"v001\", output_dir: nil, upload_s3: true, enrich_langfuse: true)'"` |
| Export task datasets (S3 → S3) | `kamal app exec "bin/zaimu_tomo eval 'ZaimuTomo.Release.export_dataset!(from_s3: true, version: \"v001\", output_dir: nil, upload_s3: true)'"` |
| Publish eval slice to Langfuse | `kamal app exec "bin/zaimu_tomo eval 'ZaimuTomo.Release.publish_dataset_to_langfuse!(s3_key: \"datasets/v001/exports/eval/challenge.jsonl\", dataset: \"invoice-eval-challenge-v001\", task: \"extraction\")'"` |

Locally, the equivalents are `mix ecto.migrate`, `mix zaimu_tomo.recover_stuck_documents [--confirm]`, `mix zaimu_tomo.verify_storage`, `mix zaimu_tomo.backfill_document_fingerprints [--confirm-reuse ID]...`, `mix zaimu_tomo.migrate_to_s3 --source-dir PATH`, `mix zaimu_tomo.dataset.build`, `mix zaimu_tomo.dataset.export`, and `mix zaimu_tomo.dataset.publish_langfuse`.

## Document processing

### Watching jobs

OCR (`DocumentProcessing.OCRJob`) and verification (`DocumentProcessing.VerificationJob`) run on the Oban `documents` queue, statement extraction (`Statements.ExtractJob`) runs on the `statements` queue, and TypeSafe shadow runs on the `typesafe` queue.
There is no Oban Web UI. Inspect jobs from `kamal console`:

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

### Document fingerprint backfill

Uploads record a SHA-256 of their exact bytes (`documents.content_sha256`), and
postings copy it to `journal_entries.source_document_sha256`. Rows created
before the `20261017120000` migration have no fingerprint until this one-off
backfill reads their objects. The unique index exists before it runs, so it is
safe while the app stays online; no upload or approval pause is needed.

1. Run `kamal backfill_document_fingerprints`. It hashes every document with a
   null digest through the storage facade, then copies digests to journal
   entries one row at a time, oldest posting first. The report lists IDs and
   counts only, never bytes or digests. It exits non-zero while coverage is
   incomplete.
2. Read the report:
   - **Missing object / read failure:** the digest stays null; that document and
     its entries have no exact-file protection. Restore the object if a backup
     has it (then rerun), otherwise record the partial coverage.
   - **Collision:** two historical postings of the same user have identical
     bytes. The later entry stays null and is named with the entry it collides
     with. Nothing is deleted or merged. Review both entries in the ledger:
     a genuine duplicate is corrected through the normal ledger process; a
     legitimate reuse (for example, the same QR-bill for two periods) is
     confirmed by a human.
3. To record a human-confirmed reuse, rerun with the later entry's ID:
   `kamal app exec "bin/backfill_document_fingerprints <journal_entry_id> ..."`
   (locally, `mix zaimu_tomo.backfill_document_fingerprints --confirm-reuse <id>`).
   The entry gets its digest and `source_file_reuse_confirmed` in one update. An
   ID that does not collide is reported as unused and left unchanged.
4. Rerun after any resolution until it reports complete coverage, or until the
   only remaining rows are documented missing objects.

This is the only permitted update of an existing entry's fingerprint. The
`journal_entries_guard_fingerprint` trigger allows it because it fills a missing
digest. The trigger refuses any change once a digest is set.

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

## Legacy upload volume

Before August 2026, document bytes lived in `priv/uploads` on a Docker volume
(`zaimu_tomo_uploads`). The migration release copied them to RustFS with
`bin/migrate_to_s3` (HEAD first, upload only missing objects, never overwrite or
delete) and verified them with `bin/verify_storage`. The volume mount in
`config/deploy.yml` and the directory in the `Dockerfile` remain until a restore
check is recorded. After that, remove both in a cleanup release and update
[architecture.md §11](architecture.md#11-risks-and-technical-debt).

## Completing legacy bookings

Entries approved before booking became part of posting can still lack a category
or a need/want choice. This one-off copies the choice from the same user's posted
entries with the same issuer, but only when they all agree on the missing values.
Bookings a person has already decided are passed at run time, so real ledger
data stays out of this repository. They book through normal posting, including
their tax treatment, so they apply to `uncategorized` entries only. A decision
for an entry that is already posted is listed as failed (`:already_posted`) and
changes nothing, because a posted entry is final:

```elixir
manual: %{{ENTRY_ID, ~s(lowercase trimmed issuer)} =>
  %{category: ~s(CATEGORY), need_or_want: ~s(need), tax_status: ~s(undecided)}}
```

1. Run the dry run from the quick reference and read each planned booking. Add
   the `manual:` option next to `confirm:` in the command if you need it.
2. Run the apply command. Each copied booking writes a `journal_entry_posted`
   event with `source: "legacy_booking_backfill"` and its previous values, and
   leaves tax claims and notes untouched.
3. Book each entry listed under **Book by hand** on the invoice page it names.

A rerun only considers entries that are still incomplete. An uncategorized entry
that gets booked starts counting in the posted spending totals for its date.

## Database access

The Postgres accessory's host port listens only on loopback. Use an SSH tunnel
from the operator machine, or `kamal accessory exec db "psql -U zaimu_tomo zaimu_tomo_prod"`.
