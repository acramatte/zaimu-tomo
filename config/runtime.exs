import Config

# Generic env-var integer parser shared by the TypeSafe and Oban queue config
# below. Raises on a non-integer or sub-minimum value so a typo'd env var fails
# loudly at boot instead of silently disabling a queue.
parse_integer_env = fn name, default, minimum ->
  case Integer.parse(System.get_env(name, Integer.to_string(default))) do
    {value, ""} when value >= minimum ->
      value

    _invalid ->
      raise ArgumentError, "#{name} must be an integer greater than or equal to #{minimum}"
  end
end

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/zaimu_tomo start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :zaimu_tomo, ZaimuTomoWeb.Endpoint, server: true
end

config :zaimu_tomo, ZaimuTomoWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

# Comma-separated allowlist of account emails permitted to access operator
# dashboards under /admin. Fails closed when unset in prod and test; defaults
# to the seeded demo account in local dev.
admin_emails =
  case System.get_env("ADMIN_EMAILS") do
    nil ->
      if config_env() == :dev, do: ["demo@zaimutomo.test"], else: []

    raw ->
      raw
      |> String.split(",", trim: true)
      |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
  end

config :zaimu_tomo, :admin_emails, admin_emails

config :zaimu_tomo, :mistral,
  provider: :openai,
  base_url: System.get_env("MISTRAL_URL", "https://api.mistral.ai/v1"),
  api_key: System.get_env("MISTRAL_API_KEY")

if config_env() != :test do
  config :zaimu_tomo, :storage,
    endpoint: System.get_env("S3_ENDPOINT", "http://localhost:9000"),
    region: System.get_env("S3_REGION", "eu-central-1"),
    access_key_id: System.get_env("S3_ACCESS_KEY_ID", "rustfsadmin"),
    secret_access_key: System.get_env("S3_SECRET_ACCESS_KEY", "rustfsadmin"),
    bucket: System.get_env("S3_BUCKET", "zaimu-tomo-dev"),
    path_style: System.get_env("S3_PATH_STYLE", "true") == "true"

  typesafe_api_key = System.get_env("TYPESAFE_API_KEY")

  typesafe_review_threshold =
    case Float.parse(System.get_env("TYPESAFE_REVIEW_THRESHOLD", "0.7")) do
      {threshold, ""} when threshold >= 0 and threshold <= 1 ->
        threshold

      _invalid ->
        raise ArgumentError,
              "TYPESAFE_REVIEW_THRESHOLD must be a number between 0 and 1"
    end

  config :zaimu_tomo, :typesafe,
    enabled: is_binary(typesafe_api_key) and typesafe_api_key != "",
    api_key: typesafe_api_key,
    base_url: System.get_env("TYPESAFE_URL", "https://api.typesafe.ai"),
    model: System.get_env("TYPESAFE_MODEL", "jev-latest"),
    review_threshold: typesafe_review_threshold,
    receive_timeout: parse_integer_env.("TYPESAFE_RECEIVE_TIMEOUT", 30_000, 1),
    total_timeout: parse_integer_env.("TYPESAFE_TOTAL_TIMEOUT", 10_000, 1),
    max_retries: parse_integer_env.("TYPESAFE_MAX_RETRIES", 0, 0)

  document_intelligence_enabled? =
    case System.get_env("DOCUMENT_INTELLIGENCE_ENABLED", "true")
         |> String.trim()
         |> String.downcase() do
      val when val in ["true", "1", "yes"] ->
        true

      val when val in ["false", "0", "no"] ->
        false

      _invalid ->
        raise ArgumentError,
              "DOCUMENT_INTELLIGENCE_ENABLED must be true or false"
    end

  config :zaimu_tomo, :document_intelligence_enabled, document_intelligence_enabled?

  # The documents queue is bounded so OCR + LLM runs don't fan out. Local dev
  # with a single-NPU FLM backend should set OBAN_DOCUMENTS_CONCURRENCY=1.
  # The typesafe queue bounds concurrent TypeSafe shadow verification runs.
  # The statements queue runs one statement (one LLM call per page) at a time
  # by default.
  config :zaimu_tomo, Oban,
    queues: [
      documents: parse_integer_env.("OBAN_DOCUMENTS_CONCURRENCY", 2, 1),
      typesafe: parse_integer_env.("TYPESAFE_MAX_CONCURRENCY", 2, 1),
      statements: parse_integer_env.("OBAN_STATEMENTS_CONCURRENCY", 1, 1),
      intelligence: parse_integer_env.("OBAN_INTELLIGENCE_CONCURRENCY", 1, 1)
    ]
end

default_extractor =
  if config_env() == :prod,
    do: [backend: :nousresearch, model: "ibm-granite/granite-4.2-8b"],
    else: [backend: :flm, model: "gemma4-it:e4b"]

default_verifier =
  if config_env() == :prod,
    do: [backend: :nousresearch, model: "qwen/qwen3.6-35b-a3b"],
    else: [backend: :flm, model: "phi4-mini-it:4b"]

default_interpreter = default_extractor
default_explainer = default_verifier

# The verifier is often a reasoning model (e.g. qwen/qwen3.6-35b-a3b) that
# spends output tokens on chain-of-thought BEFORE emitting the structured
# JSON. A small hard cap truncates it mid-reasoning (finish_reason: :length,
# empty text) and fails verification. Default generously and let the role
# override via env.
default_verifier_max_tokens = 4096

# The extractor can be a reasoning model too (granite-4.2-8b). Without an
# explicit cap ReqLLM falls back to 4096, and a long chain-of-thought then ends
# with finish_reason: :length and no structured object.
default_extractor_max_tokens = 8192

default_interpreter_max_tokens = 4096
default_explainer_max_tokens = 4096

# Extraction responses are not streamed, so the whole generation must fit in one
# receive window. ReqLLM's 30s default cuts off long generations.
default_extractor_receive_timeout = 120_000

# Verification responses are not streamed either, and the reasoning verifier
# can run past the 30s default before emitting its JSON.
default_verifier_receive_timeout = 120_000

default_interpreter_receive_timeout = 120_000
default_explainer_receive_timeout = 120_000

config :zaimu_tomo, :ai_workflow,
  extractor: [
    backend: System.get_env("AI_EXTRACTOR_BACKEND", Atom.to_string(default_extractor[:backend])),
    model: System.get_env("AI_EXTRACTOR_MODEL", default_extractor[:model]),
    max_tokens:
      System.get_env("AI_EXTRACTOR_MAX_TOKENS", Integer.to_string(default_extractor_max_tokens))
      |> String.to_integer(),
    receive_timeout:
      System.get_env(
        "AI_EXTRACTOR_RECEIVE_TIMEOUT",
        Integer.to_string(default_extractor_receive_timeout)
      )
      |> String.to_integer()
  ],
  verifier: [
    backend: System.get_env("AI_VERIFIER_BACKEND", Atom.to_string(default_verifier[:backend])),
    model: System.get_env("AI_VERIFIER_MODEL", default_verifier[:model]),
    max_tokens:
      System.get_env("AI_VERIFIER_MAX_TOKENS", Integer.to_string(default_verifier_max_tokens))
      |> String.to_integer(),
    receive_timeout:
      System.get_env(
        "AI_VERIFIER_RECEIVE_TIMEOUT",
        Integer.to_string(default_verifier_receive_timeout)
      )
      |> String.to_integer()
  ],
  interpreter: [
    backend:
      System.get_env("AI_INTERPRETER_BACKEND", Atom.to_string(default_interpreter[:backend])),
    model: System.get_env("AI_INTERPRETER_MODEL", default_interpreter[:model]),
    max_tokens:
      System.get_env(
        "AI_INTERPRETER_MAX_TOKENS",
        Integer.to_string(default_interpreter_max_tokens)
      )
      |> String.to_integer(),
    receive_timeout:
      System.get_env(
        "AI_INTERPRETER_RECEIVE_TIMEOUT",
        Integer.to_string(default_interpreter_receive_timeout)
      )
      |> String.to_integer()
  ],
  explainer: [
    backend: System.get_env("AI_EXPLAINER_BACKEND", Atom.to_string(default_explainer[:backend])),
    model: System.get_env("AI_EXPLAINER_MODEL", default_explainer[:model]),
    max_tokens:
      System.get_env("AI_EXPLAINER_MAX_TOKENS", Integer.to_string(default_explainer_max_tokens))
      |> String.to_integer(),
    receive_timeout:
      System.get_env(
        "AI_EXPLAINER_RECEIVE_TIMEOUT",
        Integer.to_string(default_explainer_receive_timeout)
      )
      |> String.to_integer()
  ]

config :zaimu_tomo, :ollama,
  # Native ReqLLM Ollama provider: no Authorization header is sent, so
  # OLLAMA_API_KEY is no longer read.
  provider: :ollama,
  base_url: System.get_env("OLLAMA_URL", "http://localhost:11434/v1"),
  api_key: nil

config :zaimu_tomo, :flm,
  provider: :openai,
  base_url: System.get_env("FLM_URL", "http://localhost:52625/v1"),
  api_key: System.get_env("FLM_API_KEY", "ollama")

config :zaimu_tomo, :nousresearch,
  provider: :openai,
  base_url: System.get_env("NOUSRESEARCH_URL", "https://inference-api.nousresearch.com/v1"),
  api_key: System.get_env("NOUSRESEARCH_API_KEY")

langfuse_public_key = System.get_env("LANGFUSE_PUBLIC_KEY")
langfuse_secret_key = System.get_env("LANGFUSE_SECRET_KEY")

langfuse_base_url =
  System.get_env("LANGFUSE_BASE_URL", "https://cloud.langfuse.com")
  |> String.trim_trailing("/")

langfuse_enabled? =
  case {langfuse_public_key, langfuse_secret_key} do
    {public_key, secret_key}
    when public_key in [nil, ""] and secret_key in [nil, ""] ->
      false

    {public_key, secret_key}
    when is_binary(public_key) and public_key != "" and
           is_binary(secret_key) and secret_key != "" ->
      true

    _ ->
      raise "LANGFUSE_PUBLIC_KEY and LANGFUSE_SECRET_KEY must either both be set or both be unset"
  end

config :zaimu_tomo, :langfuse,
  enabled: langfuse_enabled?,
  environment: Atom.to_string(config_env()),
  public_key: langfuse_public_key,
  secret_key: langfuse_secret_key,
  base_url: langfuse_base_url

if langfuse_enabled? do
  langfuse_authorization = Base.encode64("#{langfuse_public_key}:#{langfuse_secret_key}")

  config :opentelemetry, :processors,
    otel_batch_processor: %{
      exporter:
        {:opentelemetry_exporter,
         %{
           # `opentelemetry_exporter` appends `/v1/traces` to configured endpoints.
           endpoints: ["#{langfuse_base_url}/api/public/otel"],
           headers: [
             {"authorization", "Basic #{langfuse_authorization}"},
             {"x-langfuse-ingestion-version", "4"}
           ]
         }}
    }
else
  config :opentelemetry, traces_exporter: :none
end

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :zaimu_tomo, ZaimuTomo.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :zaimu_tomo, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :zaimu_tomo, ZaimuTomoWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://hexdocs.pm/bandit/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :zaimu_tomo, ZaimuTomoWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://hexdocs.pm/plug/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :zaimu_tomo, ZaimuTomoWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  # ## Configuring the mailer
  #
  # In production you need to configure the mailer to use a different adapter.
  # Here is an example configuration for Mailgun:
  #
  #     config :zaimu_tomo, ZaimuTomo.Mailer,
  #       adapter: Swoosh.Adapters.Mailgun,
  #       api_key: System.get_env("MAILGUN_API_KEY"),
  #       domain: System.get_env("MAILGUN_DOMAIN")
  #
  # Most non-SMTP adapters require an API client. Swoosh supports Req, Hackney,
  # and Finch out-of-the-box. This configuration is typically done at
  # compile-time in your config/prod.exs:
  #
  #     config :swoosh, :api_client, Swoosh.ApiClient.Req
  #
  # See https://hexdocs.pm/swoosh/Swoosh.html#module-installation for details.
end
