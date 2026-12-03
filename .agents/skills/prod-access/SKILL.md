---
name: prod-access
description: >-
  Runbook for accessing ZaimuTomo production services (RustFS S3, datasets,
  Kamal app containers, and Postgres) over SSH tunnels and `kamal app exec`.
  Use whenever the user asks to pull or push production S3 objects or datasets
  with `rclone`, pass a local file (such as `audit_overlay.jsonl`) into a
  production `Release` eval task, or connect to production RustFS or Postgres.
---

# ZaimuTomo Production Access

Production runs behind Kamal 2 on a single VPS (`config/deploy.yml`). RustFS
publishes no host port and Postgres listens only on loopback; all operator
access goes over SSH using variables loaded from `.kamal/secrets`.

Never hardcode or print real hostnames, IPs, credentials, or host ports — always
reference environment variables (`KAMAL_SSH_USER`, `KAMAL_SSH_HOST`,
`S3_SECRET_ACCESS_KEY`, `S3_BUCKET`, `S3_ACCESS_KEY_ID`, `S3_REGION`).

## 1. Accessing Production RustFS (S3) via SSH Tunnel + `rclone`

Use an on-demand ControlMaster SSH tunnel to the `zaimu-tomo-rustfs` container's
Docker network IP and `rclone`'s stateless `:s3:` backend.

- Always look up `zaimu-tomo-rustfs`'s Docker IP dynamically (it changes on
  container recreate).
- Always pass `-o ExitOnForwardFailure=yes` and pick a non-default local port
  (for example `19009`, avoiding local dev RustFS on `9000` or stale tunnels)
  so `rclone` never talks to the wrong listener.
- Prefer `rclone copy` / `rclone copyto` over `sync` — the production bucket has
  versioning and Object Lock enabled.
- Check whether the user is running `bash` or `fish` before emitting shell
  variable syntax (`VAR=$(...)` in `bash`, `set VAR (...)` in `fish`).

### `bash` template

```bash
set -a; source .kamal/secrets; set +a

LOCAL_PORT="${LOCAL_PORT:-19009}"
S3_BUCKET="${S3_BUCKET:-zaimu-tomo-prod}"
S3_ACCESS_KEY_ID="${S3_ACCESS_KEY_ID:-zaimu_tomo}"
S3_REGION="${S3_REGION:-eu-central-1}"

RUSTFS_IP=$(ssh "$KAMAL_SSH_USER@$KAMAL_SSH_HOST" \
  "docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' zaimu-tomo-rustfs | awk '{print \$1}'")

ssh -f -N -M -S /tmp/rustfs-tunnel.sock \
  -o ExitOnForwardFailure=yes \
  -L "${LOCAL_PORT}:${RUSTFS_IP}:9000" \
  "$KAMAL_SSH_USER@$KAMAL_SSH_HOST" && {
    export RCLONE_S3_PROVIDER=Other
    export RCLONE_S3_ENDPOINT="http://localhost:${LOCAL_PORT}"
    export RCLONE_S3_REGION="$S3_REGION"
    export RCLONE_S3_FORCE_PATH_STYLE=true
    export RCLONE_S3_ACCESS_KEY_ID="$S3_ACCESS_KEY_ID"
    export RCLONE_S3_SECRET_ACCESS_KEY="$S3_SECRET_ACCESS_KEY"

    # Examples:
    # rclone ls ":s3:${S3_BUCKET}/datasets"
    # rclone copy ":s3:${S3_BUCKET}/datasets/v001" ./datasets/v001
    # rclone copyto ./datasets/audit_overlay.jsonl ":s3:${S3_BUCKET}/datasets/v001/audit_overlay.jsonl"

    ssh -S /tmp/rustfs-tunnel.sock -O exit "$KAMAL_SSH_USER@$KAMAL_SSH_HOST"
}
```

### Verification

- Confirm the tunnel closed cleanly (`Exit request sent.`) and that local files
  exist with expected line counts (for example `wc -l ./datasets/v001/canonical.jsonl`).
- If `rclone` returns `403 Forbidden`, verify that `ssh` did not hit
  `Address already in use` and that `$S3_SECRET_ACCESS_KEY` is non-empty.

## 2. Passing Local Files into `kamal app exec`

`kamal app exec` (without `--reuse`) launches an ephemeral `docker run --rm`
container per invocation. A file written in one `kamal app exec` call will not
exist in the next call.

For small local inputs such as `audit_overlay.jsonl`, base64-encode locally and
decode directly inside a single `bin/zaimu_tomo eval` invocation — avoiding
nested `sh -c` quoting issues — and assert the expected count before running the
task (`bash`):

```bash
OVERLAY_B64=$(base64 -w 0 datasets/audit_overlay.jsonl)

kamal app exec "bin/zaimu_tomo eval 'File.write!(\"/tmp/audit_overlay.jsonl\", Base.decode64!(\"$OVERLAY_B64\")); {:ok, ov} = ZaimuTomo.Datasets.AuditOverlay.load(\"/tmp/audit_overlay.jsonl\"); true = map_size(ov) > 0; ZaimuTomo.Release.build_dataset!(version: \"v001\", output_dir: nil, upload_s3: true, enrich_langfuse: true, audit_overlay: \"/tmp/audit_overlay.jsonl\")'"
```

## 3. Other Production Tasks

See [docs/operations.md](../../../docs/operations.md) for the full runbook,
including `kamal console`, `kamal migrate`, `kamal verify_storage`, dataset
export/Langfuse publish commands, and Postgres access via
`kamal accessory exec db "psql -U zaimu_tomo zaimu_tomo_prod"`.
