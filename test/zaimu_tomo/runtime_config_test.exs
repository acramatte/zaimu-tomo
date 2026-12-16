defmodule ZaimuTomo.RuntimeConfigTest do
  use ExUnit.Case, async: false

  alias ZaimuTomo.DocumentProcessing.OCRJob
  alias ZaimuTomo.Statements.ExtractJob
  alias ZaimuTomo.TypeSafeVerification

  @runtime_path Path.expand("../../config/runtime.exs", __DIR__)
  @prod_path Path.expand("../../config/prod.exs", __DIR__)
  @typesafe_env ~w(
    TYPESAFE_API_KEY
    TYPESAFE_URL
    TYPESAFE_MODEL
    TYPESAFE_REVIEW_THRESHOLD
    TYPESAFE_RECEIVE_TIMEOUT
    TYPESAFE_TOTAL_TIMEOUT
    TYPESAFE_MAX_RETRIES
    TYPESAFE_MAX_CONCURRENCY
    OBAN_DOCUMENTS_CONCURRENCY
    OBAN_STATEMENTS_CONCURRENCY
    LANGFUSE_PUBLIC_KEY
    LANGFUSE_SECRET_KEY
    LANGFUSE_BASE_URL
    FORCE_SSL
  )

  setup do
    original = Map.new(@typesafe_env, &{&1, System.get_env(&1)})
    Enum.each(@typesafe_env, &System.delete_env/1)
    System.put_env("LANGFUSE_PUBLIC_KEY", "")
    System.put_env("LANGFUSE_SECRET_KEY", "")

    on_exit(fn ->
      Enum.each(original, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  test "keeps TypeSafe disabled for a blank API key and accepts threshold boundaries" do
    System.put_env("TYPESAFE_API_KEY", "")
    assert read_typesafe_config()[:review_threshold] == 0.5

    for threshold <- ["0", "1"] do
      System.put_env("TYPESAFE_REVIEW_THRESHOLD", threshold)
      config = read_typesafe_config()

      refute config[:enabled]
      assert config[:review_threshold] == String.to_float(threshold <> ".0")
    end
  end

  test "loads TypeSafe endpoint, model, timeout, retry, and concurrency overrides" do
    System.put_env(%{
      "TYPESAFE_API_KEY" => "typesafe-secret",
      "TYPESAFE_URL" => "https://typesafe.internal",
      "TYPESAFE_MODEL" => "jev-pinned",
      "TYPESAFE_REVIEW_THRESHOLD" => "0.85",
      "TYPESAFE_RECEIVE_TIMEOUT" => "4000",
      "TYPESAFE_TOTAL_TIMEOUT" => "5000",
      "TYPESAFE_MAX_RETRIES" => "1",
      "TYPESAFE_MAX_CONCURRENCY" => "3"
    })

    config = read_typesafe_config()

    assert config[:enabled]
    assert config[:base_url] == "https://typesafe.internal"
    assert config[:model] == "jev-pinned"
    assert config[:review_threshold] == 0.85
    assert config[:receive_timeout] == 4_000
    assert config[:total_timeout] == 5_000
    assert config[:max_retries] == 1

    # TYPESAFE_MAX_CONCURRENCY now feeds the Oban :typesafe queue limit.
    oban_queues = read_oban_queues()
    assert oban_queues[:typesafe] == 3
    assert oban_queues[:documents] == 2
  end

  test "sizes the statements queue from OBAN_STATEMENTS_CONCURRENCY, one by default" do
    assert read_oban_queues()[:statements] == 1

    System.put_env("OBAN_STATEMENTS_CONCURRENCY", "3")
    assert read_oban_queues()[:statements] == 3

    System.put_env("OBAN_STATEMENTS_CONCURRENCY", "0")

    assert_raise ArgumentError,
                 "OBAN_STATEMENTS_CONCURRENCY must be an integer greater than or equal to 1",
                 &read_oban_queues/0
  end

  test "rejects malformed review thresholds" do
    System.put_env("TYPESAFE_REVIEW_THRESHOLD", "not-a-probability")

    assert_raise ArgumentError,
                 "TYPESAFE_REVIEW_THRESHOLD must be a number between 0 and 1",
                 &read_typesafe_config/0
  end

  test "rejects malformed timeout, retry, and concurrency values" do
    for {name, value, minimum} <- [
          {"TYPESAFE_TOTAL_TIMEOUT", "0", 1},
          {"TYPESAFE_MAX_RETRIES", "-1", 0},
          {"TYPESAFE_MAX_CONCURRENCY", "many", 1}
        ] do
      System.put_env(name, value)

      assert_raise ArgumentError,
                   "#{name} must be an integer greater than or equal to #{minimum}",
                   &read_typesafe_config/0

      System.delete_env(name)
    end
  end

  test "Oban.Lifeline rescue_after exceeds every Oban worker's timeout" do
    rescue_after_ms = read_lifeline_rescue_after_ms()
    workers = oban_workers()

    assert OCRJob in workers
    assert ExtractJob in workers
    assert TypeSafeVerification.Worker in workers

    for worker <- [OCRJob, ExtractJob] do
      timeout_ms = worker.timeout(%Oban.Job{})
      assert is_integer(timeout_ms) and timeout_ms > 0
      assert rescue_after_ms > timeout_ms
    end

    for worker <- workers do
      assert_timeout_below_lifeline(worker, rescue_after_ms)
    end
  end

  test "rejects partial Langfuse credentials including empty strings paired with a key" do
    for {public_key, secret_key} <- [
          {"pk-set", nil},
          {"pk-set", ""},
          {nil, "sk-set"},
          {"", "sk-set"}
        ] do
      put_or_delete_env("LANGFUSE_PUBLIC_KEY", public_key)
      put_or_delete_env("LANGFUSE_SECRET_KEY", secret_key)

      assert_raise RuntimeError,
                   "LANGFUSE_PUBLIC_KEY and LANGFUSE_SECRET_KEY must either both be set or both be unset",
                   &read_runtime_config/0
    end
  end

  test "disables Langfuse when both keys are unset or blank and enables it when both are present" do
    for {public_key, secret_key} <- [{nil, nil}, {"", ""}, {nil, ""}, {"", nil}] do
      put_or_delete_env("LANGFUSE_PUBLIC_KEY", public_key)
      put_or_delete_env("LANGFUSE_SECRET_KEY", secret_key)

      refute read_runtime_config() |> get_in([:zaimu_tomo, :langfuse, :enabled])
    end

    System.put_env("LANGFUSE_PUBLIC_KEY", "pk-test")
    System.put_env("LANGFUSE_SECRET_KEY", "sk-test")
    System.put_env("LANGFUSE_BASE_URL", "https://langfuse.example/")

    langfuse = read_runtime_config() |> get_in([:zaimu_tomo, :langfuse])
    assert langfuse[:enabled]
    assert langfuse[:base_url] == "https://langfuse.example"
  end

  test "prod.exs nests exclude inside force_ssl when FORCE_SSL is enabled" do
    refute Keyword.has_key?(read_prod_endpoint_config(), :force_ssl)

    for value <- ~w(true 1) do
      System.put_env("FORCE_SSL", value)
      endpoint = read_prod_endpoint_config()

      refute Keyword.has_key?(endpoint, :exclude)

      assert endpoint[:force_ssl] == [
               rewrite_on: [:x_forwarded_proto],
               exclude: [
                 paths: ["/health", "/up"],
                 hosts: ["localhost", "127.0.0.1"]
               ]
             ]
    end
  end

  test "prod runtime defaults use nousresearch with valid vendor/model IDs, json_schema mode, and reasoning budgets, and honor env overrides" do
    env_vars = ~w(
      DATABASE_URL
      SECRET_KEY_BASE
      AI_EXTRACTOR_BACKEND
      AI_EXTRACTOR_MODEL
      AI_EXTRACTOR_MAX_TOKENS
      AI_EXTRACTOR_RECEIVE_TIMEOUT
      AI_VERIFIER_BACKEND
      AI_VERIFIER_MODEL
      AI_VERIFIER_MAX_TOKENS
      AI_VERIFIER_RECEIVE_TIMEOUT
    )

    original = Map.new(env_vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(original, fn {name, value} -> put_or_delete_env(name, value) end)
    end)

    Enum.each(env_vars, &System.delete_env/1)
    System.put_env("DATABASE_URL", "ecto://postgres:postgres@localhost/zaimu_tomo_prod")
    System.put_env("SECRET_KEY_BASE", String.duplicate("a", 64))

    config = Config.Reader.read!(@runtime_path, env: :prod)
    extractor = get_in(config, [:zaimu_tomo, :ai_workflow, :extractor])
    verifier = get_in(config, [:zaimu_tomo, :ai_workflow, :verifier])

    assert extractor[:backend] == "nousresearch"
    assert verifier[:backend] == "nousresearch"
    assert extractor[:model] =~ ~r/\A[a-z0-9._-]+\/[a-z0-9._:-]+\z/i
    assert verifier[:model] =~ ~r/\A[a-z0-9._-]+\/[a-z0-9._:-]+\z/i
    assert extractor[:max_tokens] >= 8192
    assert verifier[:max_tokens] >= 4096
    assert extractor[:receive_timeout] >= 60_000
    assert verifier[:receive_timeout] >= 60_000
    assert get_in(config, [:zaimu_tomo, :nousresearch, :structured_output_mode]) == :json_schema

    System.put_env(%{
      "AI_EXTRACTOR_BACKEND" => "mistral",
      "AI_EXTRACTOR_MODEL" => "custom/extractor-override",
      "AI_VERIFIER_BACKEND" => "nousresearch",
      "AI_VERIFIER_MODEL" => "custom/verifier-override"
    })

    overridden = Config.Reader.read!(@runtime_path, env: :prod)

    assert get_in(overridden, [:zaimu_tomo, :ai_workflow, :extractor, :backend]) == "mistral"

    assert get_in(overridden, [:zaimu_tomo, :ai_workflow, :extractor, :model]) ==
             "custom/extractor-override"

    assert get_in(overridden, [:zaimu_tomo, :ai_workflow, :verifier, :backend]) == "nousresearch"

    assert get_in(overridden, [:zaimu_tomo, :ai_workflow, :verifier, :model]) ==
             "custom/verifier-override"
  end

  defp assert_timeout_below_lifeline(worker, rescue_after_ms) do
    case worker.timeout(%Oban.Job{}) do
      :infinity ->
        :ok

      timeout_ms when is_integer(timeout_ms) and timeout_ms > 0 ->
        message =
          "Oban.Lifeline rescue_after (#{rescue_after_ms}ms) must exceed " <>
            "#{inspect(worker)}.timeout/1 (#{timeout_ms}ms)"

        assert rescue_after_ms > timeout_ms, message
    end
  end

  defp read_lifeline_rescue_after_ms do
    plugins =
      :zaimu_tomo
      |> Application.fetch_env!(Oban)
      |> Keyword.fetch!(:plugins)

    lifeline_opts =
      Enum.find_value(plugins, fn
        {Oban.Lifeline, opts} -> opts
        Oban.Lifeline -> [rescue_after: :timer.minutes(60)]
        _other -> nil
      end)

    assert is_list(lifeline_opts), "expected Oban.Lifeline plugin to be configured"

    lifeline_opts
    |> Keyword.fetch!(:rescue_after)
    |> Oban.Period.to_milliseconds()
  end

  defp oban_workers do
    {:ok, modules} = :application.get_key(:zaimu_tomo, :modules)
    Enum.filter(modules, &oban_worker?/1)
  end

  defp oban_worker?(module) do
    Code.ensure_loaded?(module) and Oban.Worker in behaviours(module)
  end

  defp behaviours(module) do
    module.module_info(:attributes)
    |> Keyword.get_values(:behaviour)
    |> List.flatten()
  end

  defp read_typesafe_config do
    read_runtime_config()
    |> get_in([:zaimu_tomo, :typesafe])
  end

  defp read_oban_queues do
    read_runtime_config()
    |> get_in([:zaimu_tomo, Oban])
    |> Keyword.fetch!(:queues)
  end

  defp read_runtime_config do
    Config.Reader.read!(@runtime_path, env: :dev)
  end

  defp read_prod_endpoint_config do
    Config.Reader.read!(@prod_path, env: :prod)
    |> get_in([:zaimu_tomo, ZaimuTomoWeb.Endpoint])
  end

  defp put_or_delete_env(name, nil), do: System.delete_env(name)
  defp put_or_delete_env(name, value), do: System.put_env(name, value)
end
