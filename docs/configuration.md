# Configuration reference

All runtime configuration is read from environment variables in
`config/runtime.exs`, at boot in every environment. Compile-time defaults live
in `config/config.exs` and `config/{dev,test,prod}.exs`. Production values that
are not secret are in `config/deploy.yml` (`env.clear`). Secrets are listed
there under `env.secret` and in `.kamal/secrets.example`.

**Rule:** when you add, rename, or remove an env var, update this table,
`config/deploy.yml`, and `.kamal/secrets.example` (if it is a secret) in the
same commit.

## Core (Phoenix and database)

| Variable | Default | Notes |
|---|---|---|
| `PHX_SERVER` | unset | `true` starts the endpoint in a release (set in the image). |
| `PHX_HOST` | `example.com` (runtime) | Public host name used for URL generation (overridden in `config/deploy.yml` in prod). |
| `PORT` | `4000` | HTTP port inside the container. |
| `SECRET_KEY_BASE` | — | **Secret.** Required in prod (`mix phx.gen.secret`). |
| `DATABASE_URL` | — | **Secret.** Required in prod. |
| `POOL_SIZE` | `10` | Ecto pool size. |
| `ECTO_IPV6` | unset | `true` or `1` to connect over IPv6. |
| `DNS_CLUSTER_QUERY` | unset | Unused (single node). |
| `POSTGRES_PORT` | `5432` | Dev/test only: host port of the Compose Postgres. |
| `FORCE_SSL` | unset | **Build-time.** `true` or `1` enables `force_ssl` (excluding `/health`, `/up`, `localhost`, and `127.0.0.1`). Set under `builder.args` in `config/deploy.yml` (or pass `--build-arg FORCE_SSL=true` to `docker build`). |

## Object storage (S3-compatible)

| Variable | Default (dev) | Notes |
|---|---|---|
| `S3_ENDPOINT` | `http://localhost:9000` | Prod: the RustFS accessory over Docker DNS. |
| `S3_REGION` | `eu-central-1` | |
| `S3_BUCKET` | `zaimu-tomo-dev` | Prod value set in `config/deploy.yml`. Must be created with versioning and Object Lock. |
| `S3_PATH_STYLE` | `true` | `false` for virtual-hosted providers. |
| `S3_ACCESS_KEY_ID` | `rustfsadmin` | Prod value set in `config/deploy.yml`. |
| `S3_SECRET_ACCESS_KEY` | `rustfsadmin` | **Secret.** Currently equal to the RustFS root secret (`RUSTFS_SECRET_KEY`). |

Tests always use `ZaimuTomo.Storage.Memory`, so these variables are not read in `:test`.

## AI pipeline

| Variable | Default (dev / prod) | Notes |
|---|---|---|
| `MISTRAL_API_KEY` | — | **Secret.** Required for OCR. |
| `MISTRAL_URL` | `https://api.mistral.ai/v1` | |
| `AI_EXTRACTOR_BACKEND` | `flm` / `nousresearch` | `flm`, `ollama`, `mistral`, or `nousresearch`. |
| `AI_EXTRACTOR_MODEL` | `gemma4-it:e4b` / `ibm-granite/granite-4.2-8b` | |
| `AI_EXTRACTOR_MAX_TOKENS` | `8192` | Output cap for the extractor. Reasoning models spend tokens before the JSON; at the old implicit 4096 cap they ended with no structured object. |
| `AI_EXTRACTOR_RECEIVE_TIMEOUT` | `120000` | Milliseconds the extractor waits for a response (not streamed). Extractor requests are not retried inside ReqLLM; Oban retries the job. The whole generation, up to `AI_EXTRACTOR_MAX_TOKENS`, must finish in this window: raise it with the cap, or for a slower backend. |
| `AI_VERIFIER_BACKEND` | `flm` / `nousresearch` | |
| `AI_VERIFIER_MODEL` | `phi4-mini-it:4b` / `qwen/qwen3.6-35b-a3b` | |
| `AI_VERIFIER_MAX_TOKENS` | `4096` | Reasoning verifiers need room before the JSON. |
| `AI_VERIFIER_RECEIVE_TIMEOUT` | `120000` | Milliseconds the verifier waits for a response (not streamed). Each `VerificationJob` attempt sends one request; a timeout is retried by the job with backoff, and the job's own timeout is this value plus 30 seconds. |
| `NOUSRESEARCH_API_KEY` | — | **Secret.** |
| `NOUSRESEARCH_URL` | `https://inference-api.nousresearch.com/v1` | |
| `FLM_URL` / `FLM_API_KEY` | `http://localhost:52625/v1` / `ollama` | Any local OpenAI-compatible server. |
| `OLLAMA_URL` | `http://localhost:11434/v1` | No key is sent. |

Backend setup and model choices: [local-ai.md](local-ai.md).

## Background jobs (Oban)

| Variable | Default | Notes |
|---|---|---|
| `OBAN_DOCUMENTS_CONCURRENCY` | `2` | `documents` queue limit. Use `1` with a single local NPU. |
| `TYPESAFE_MAX_CONCURRENCY` | `2` | `typesafe` queue limit. |
| `OBAN_STATEMENTS_CONCURRENCY` | `1` | `statements` queue limit. Each statement makes one extractor call per page, so keep it low on a local backend. |

Invalid integers make boot fail on purpose.

## TypeSafe shadow verification (optional)

Enabled only when `TYPESAFE_API_KEY` is non-empty.

| Variable | Default | Notes |
|---|---|---|
| `TYPESAFE_API_KEY` | unset | **Secret.** |
| `TYPESAFE_URL` | `https://api.typesafe.ai` | Only for a compatible endpoint override. |
| `TYPESAFE_MODEL` | `jev-latest` | |
| `TYPESAFE_REVIEW_THRESHOLD` | `0.7` | 0–1. A field whose error probability is at or above this is a shadow `needs_review` issue. |
| `TYPESAFE_TOTAL_TIMEOUT` | `10000` ms | Whole-call deadline. |
| `TYPESAFE_RECEIVE_TIMEOUT` | `30000` ms | Inactivity timeout. |
| `TYPESAFE_MAX_RETRIES` | `0` | HTTP-level retries. |

Results are shown on the review page under **Quality checks → View independent check**.
Logs show `[TypeSafe] Shadow verification started|succeeded|failed|skipped`.

## Clairic offline evaluation (optional)

Used by `ZaimuTomo.ClairicClient` and `mix zaimu_tomo.dataset.eval_clairic` to benchmark Cloudflare Clairic (`@cf/cloudflare/clairic` / `@cf/cloudflare/clairic-flash`) against exported `eval/*.jsonl` datasets. Never called on the live document-processing path, intentionally omitted from `config/deploy.yml` so offline eval credentials do not live in the always-on web container, and validated on demand rather than failing web-app boot.

| Variable | Default | Notes |
|---|---|---|
| `CLAIRIC_ENDPOINT_STYLE` | `cloudflare` | `cloudflare` (Workers AI REST envelope) or `direct` (raw `systemone` JSON endpoint, e.g. a Hugging Face Dedicated Inference Endpoint). |
| `CLAIRIC_URL` | `https://api.cloudflare.com/client/v4` (`cloudflare`) / unset (`direct`) | API base URL for `cloudflare`, or the full prediction URL for `direct` (required in `direct` mode). |
| `CLAIRIC_ACCOUNT_ID` | unset | Cloudflare account ID (required when `CLAIRIC_ENDPOINT_STYLE=cloudflare`). |
| `CLAIRIC_API_TOKEN` | unset | **Secret.** Bearer token for Workers AI or the direct inference endpoint. |
| `CLAIRIC_MODEL` | `@cf/cloudflare/clairic` (`cloudflare`) / unset (`direct`) | Model ID in the Workers AI URL path; omitted from the JSON payload in `direct` mode unless explicitly set. |
| `CLAIRIC_RECEIVE_TIMEOUT` | `120000` ms | Receive timeout per extraction request. |
| `CLAIRIC_MAX_RETRIES` | `0` | HTTP-level transient retries in `Req` (raise e.g. to `2` when waking a scale-to-zero endpoint). |

## Langfuse and OpenTelemetry (optional)

Enabled only when both keys are set. Setting only one of them fails boot.

| Variable | Default | Notes |
|---|---|---|
| `LANGFUSE_PUBLIC_KEY` / `LANGFUSE_SECRET_KEY` | unset | **Secret.** |
| `LANGFUSE_BASE_URL` | `https://cloud.langfuse.com` | |
| `OTEL_SERVICE_NAME` | — | `zaimu-tomo` in prod. |

When disabled, there is no trace export, and the prompts come from the built-in
templates in `ZaimuTomo.Langfuse`.

## Deployment-only (Kamal)

Read by `config/deploy.yml`, not by the app: `KAMAL_SSH_HOST`,
`KAMAL_SSH_USER`, `KAMAL_PROXY_BIND_IP`, `KAMAL_REGISTRY_PASSWORD`,
`POSTGRES_PASSWORD`, `RUSTFS_SECRET_KEY`. See [deployment.md](deployment.md).

## Local tooling

| Variable | Notes |
|---|---|
| `RUSTFS_ACCESS_KEY`, `RUSTFS_SECRET_KEY`, `RUSTFS_PORT`, `RUSTFS_CONSOLE_PORT` | `docker-compose.yml` overrides for local RustFS. |
| `RUN_INTEGRATION=true` | Include `@moduletag :integration` tests (RustFS through Testcontainers). |
| `CI` | In `:test`, raises `stream_data` `max_runs` (200 in CI vs 50 locally). |
| `MIX_TEST_PARTITION` | Appends a suffix to the `:test` database name for isolated parallel test runs. |
| `CONFIRM=true` | Required by `bin/recover_stuck_documents` to enqueue stuck documents (dry run otherwise). |
| `SOURCE_DIR` | Read by `ZaimuTomo.Release.migrate_to_s3_from_env!/0`; the `bin/migrate_to_s3 <dir>` wrapper takes the directory as a positional CLI argument and exports `SOURCE_DIR` internally. |
