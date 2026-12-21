defmodule ZaimuTomo.ClefClient do
  @moduledoc """
  HTTP client for Cloudflare Workers AI Clef decision models (`clef-2`, `clef`,
  `clef-flash`, `clef-omni`) over `Req`.

  Reuses the exact `state` projection, `v2` positive support Nouls, and shadow
  result schema from `ZaimuTomo.TypeSafeClient` so offline threshold sweeps can
  compare TypeSafe Jev and Cloudflare Clef-2 apples-to-apples with zero prompt
  drift.

  Error returns are body-free so raw upstream payloads and invoice contents
  never leak into logs or reports.
  """

  alias ZaimuTomo.TypeSafeClient

  @default_base_url "https://api.cloudflare.com/client/v4"
  @default_model "clef-2"
  @default_review_threshold 0.55
  @default_receive_timeout 30_000
  @default_total_timeout 10_000
  @default_max_retries 1
  @default_retry_delay_ms 250
  @max_retry_backoff_ms 2_000
  @retryable_statuses [408, 429, 500, 502, 503, 504]

  @type config :: %{
          base_url: String.t(),
          account_id: String.t(),
          api_token: String.t(),
          path_model: String.t(),
          body_model: String.t(),
          review_threshold: float(),
          receive_timeout: pos_integer(),
          total_timeout: pos_integer(),
          max_retries: non_neg_integer(),
          retry_delay_ms: non_neg_integer(),
          req_options: keyword()
        }

  @doc """
  Returns true when Clef is configured and enabled for shadow verification.

  Honors an explicit boolean `:enabled` flag in `:zaimu_tomo, :cloudflare`, falling
  back to whether `validate_config/0` succeeds when `:enabled` is omitted.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    cfg = app_config()

    case Keyword.fetch(cfg, :enabled) do
      {:ok, enabled} when is_boolean(enabled) -> enabled
      _unset -> match?({:ok, _cfg}, validate_config())
    end
  end

  @doc "Returns the configured Clef model selector (defaults to `\"clef-2\"`)."
  @spec configured_model() :: String.t()
  def configured_model do
    case normalize_model(Keyword.get(app_config(), :model)) do
      {:ok, {_path_model, body_model}} -> body_model
      {:error, _reason} -> @default_model
    end
  end

  @doc "Returns the configured overall wall-clock timeout in milliseconds."
  @spec total_timeout() :: pos_integer()
  def total_timeout do
    case parse_int_opt(
           Keyword.get(app_config(), :total_timeout),
           @default_total_timeout,
           1,
           :invalid_total_timeout
         ) do
      {:ok, timeout} -> timeout
      {:error, _reason} -> @default_total_timeout
    end
  end

  @doc "Validates effective Cloudflare Clef configuration without issuing an HTTP request."
  @spec validate_config(keyword()) :: {:ok, config()} | {:error, atom()}
  def validate_config(opts \\ []) when is_list(opts) do
    resolve_config(opts)
  end

  @doc """
  Evaluates extracted invoice fields against `ocr_markdown` using a Cloudflare
  Clef decision model (`@cf/cloudflare/clef-2` by default) and returns the same
  shadow map format as `ZaimuTomo.TypeSafeClient.verify_extraction/4`.

  ## Options

    * `:base_url` — Cloudflare API base URL (default `https://api.cloudflare.com/client/v4`).
    * `:account_id` — Cloudflare account ID (or `CLOUDFLARE_ACCOUNT_ID`).
    * `:api_token` — Cloudflare Workers AI Bearer token (or `CLOUDFLARE_API_TOKEN`).
    * `:model` — model selector or full Workers AI ID (`"clef-2"`,
      `"@cf/cloudflare/clef-2"`, `"clef"`, `"clef-flash"`).
    * `:review_threshold` — `0.0..1.0` error probability threshold (default `0.55`).
    * `:receive_timeout` — per-attempt HTTP receive timeout in ms (default `30_000`).
    * `:total_timeout` — overall wall-clock budget across all attempts and retry
      delays in ms (default `10_000`).
    * `:max_retries` — transient retry count (default `1`).
    * `:retry_delay_ms` — base retry backoff in ms when no `Retry-After` header
      is sent (default `250`).
    * `:req_options` — extra `Req` options (e.g. `plug: {Req.Test, stub}`).
  """
  @spec verify_extraction(
          String.t(),
          TypeSafeClient.extraction_payload(),
          String.t(),
          keyword()
        ) :: {:ok, TypeSafeClient.shadow_result()} | {:error, term()}
  def verify_extraction(markdown, extracted_data, currency_hint, opts \\ []) do
    case verify_extraction_with_meta(markdown, extracted_data, currency_hint, opts) do
      {:ok, shadow} -> {:ok, shadow}
      {:error, reason, _meta} -> {:error, reason}
    end
  end

  @doc false
  @spec verify_extraction_with_meta(
          String.t(),
          TypeSafeClient.extraction_payload(),
          String.t(),
          keyword()
        ) ::
          {:ok, TypeSafeClient.shadow_result()}
          | {:error, term(), %{attempts: non_neg_integer()}}
  def verify_extraction_with_meta(markdown, extracted_data, currency_hint, opts \\ [])

  def verify_extraction_with_meta(markdown, extracted_data, currency_hint, opts)
      when is_binary(markdown) and is_binary(currency_hint) and is_list(opts) do
    with {:ok, cfg} <- tag_zero_attempts(resolve_config(opts)),
         {:ok, %{state: state, questions: questions, field_by_question: field_by_question}} <-
           tag_zero_attempts(
             TypeSafeClient.verification_payload(markdown, extracted_data, currency_hint)
           ),
         payload = build_payload(cfg.body_model, state, questions),
         {:ok, body, attempts} <- post_request(cfg, payload),
         {:ok, probabilities} <-
           tag_attempts(parse_probabilities(body, questions, field_by_question), attempts) do
      model = response_model(body, cfg.body_model)
      usage = normalize_usage(Map.get(body, "usage"))

      shadow =
        TypeSafeClient.compose_shadow_result(
          model,
          probabilities,
          cfg.review_threshold,
          usage
        )

      {:ok, if(attempts > 1, do: Map.put(shadow, "attempts", attempts), else: shadow)}
    end
  end

  def verify_extraction_with_meta(_markdown, _extracted_data, _currency_hint, _opts),
    do: {:error, :invalid_input, %{attempts: 0}}

  defp tag_zero_attempts({:error, reason}), do: {:error, reason, %{attempts: 0}}
  defp tag_zero_attempts(ok), do: ok

  defp tag_attempts({:error, reason}, attempts), do: {:error, reason, %{attempts: attempts}}
  defp tag_attempts(ok, _attempts), do: ok

  @doc """
  Formats a `{:cloudflare_error, codes}` reason as a stable, body-free class:
  `"cloudflare_error"` when Cloudflare sent no numeric codes, else
  `"cloudflare_error:<codes>"`.
  """
  @spec error_class([integer()]) :: String.t()
  def error_class([]), do: "cloudflare_error"
  def error_class(codes) when is_list(codes), do: "cloudflare_error:" <> Enum.join(codes, ",")

  @doc "Normalizes a Clef model selector or full Workers AI ID into `{path_model, body_model}`."
  @spec normalize_model(String.t() | nil) :: {:ok, {String.t(), String.t()}} | {:error, atom()}
  def normalize_model(nil), do: normalize_model(@default_model)

  def normalize_model(model) when is_binary(model) do
    trimmed = String.trim(model)

    cond do
      trimmed == "" ->
        normalize_model(@default_model)

      String.starts_with?(trimmed, "@cf/cloudflare/") ->
        selector = String.replace_prefix(trimmed, "@cf/cloudflare/", "")

        if valid_selector?(selector),
          do: {:ok, {trimmed, selector}},
          else: {:error, :invalid_model}

      valid_selector?(trimmed) ->
        {:ok, {"@cf/cloudflare/#{trimmed}", trimmed}}

      true ->
        {:error, :invalid_model}
    end
  end

  def normalize_model(_other), do: {:error, :invalid_model}

  defp valid_selector?(selector), do: selector =~ ~r/\A[a-z0-9][a-z0-9._-]*\z/

  defp resolve_config(opts) do
    merged = Keyword.merge(app_config(), opts)

    with {:ok, account_id} <-
           require_non_empty(Keyword.get(merged, :account_id), :missing_account_id),
         {:ok, api_token} <-
           require_non_empty(Keyword.get(merged, :api_token), :missing_api_token),
         {:ok, base_url} <- resolve_base_url(Keyword.get(merged, :base_url)),
         {:ok, {path_model, body_model}} <- normalize_model(Keyword.get(merged, :model)),
         {:ok, threshold} <- resolve_threshold(Keyword.get(merged, :review_threshold)),
         {:ok, receive_timeout} <-
           parse_int_opt(
             Keyword.get(merged, :receive_timeout),
             @default_receive_timeout,
             1,
             :invalid_receive_timeout
           ),
         {:ok, total_timeout} <-
           parse_int_opt(
             Keyword.get(merged, :total_timeout),
             @default_total_timeout,
             1,
             :invalid_total_timeout
           ),
         {:ok, max_retries} <-
           parse_int_opt(
             Keyword.get(merged, :max_retries),
             @default_max_retries,
             0,
             :invalid_max_retries
           ),
         {:ok, retry_delay_ms} <-
           parse_int_opt(
             Keyword.get(merged, :retry_delay_ms),
             @default_retry_delay_ms,
             0,
             :invalid_retry_delay_ms
           ) do
      {:ok,
       %{
         base_url: base_url,
         account_id: account_id,
         api_token: api_token,
         path_model: path_model,
         body_model: body_model,
         review_threshold: threshold,
         receive_timeout: receive_timeout,
         total_timeout: total_timeout,
         max_retries: max_retries,
         retry_delay_ms: retry_delay_ms,
         req_options: Keyword.get(merged, :req_options, [])
       }}
    end
  end

  defp build_payload(body_model, state, questions) do
    %{
      "model" => body_model,
      "state" => state,
      "questions" => encode_questions(questions)
    }
  end

  defp encode_questions(questions) do
    Map.new(questions, fn {id, spec} ->
      # The shared questions are all `:boolean` with `true`/`false` criteria.
      :boolean = Map.fetch!(spec, :type)

      {id,
       %{
         "type" => "noul",
         "instructions" => Map.fetch!(spec, :instructions),
         "criteria" => Map.new(Map.fetch!(spec, :criteria), fn {k, v} -> {to_string(k), v} end)
       }}
    end)
  end

  # `receive_timeout` bounds each socket read, not the call: a 200 whose body
  # trickles in, a slow connect, or a pool checkout can each run past the
  # budget. As in ReqLLM's TimeoutBudget, the attempts run in a task the caller
  # stops at the deadline, so the call ends near `total_timeout` whatever the
  # transport does. Task.async keeps `$callers`, so Req.Test stubs still apply.
  defp post_request(cfg, payload) do
    ctx = %{
      url: "#{cfg.base_url}/accounts/#{URI.encode(cfg.account_id)}/ai/run/#{cfg.path_model}",
      cfg: cfg,
      payload: payload,
      deadline_ms: System.monotonic_time(:millisecond) + cfg.total_timeout,
      counter: :atomics.new(1, [])
    }

    task = Task.async(fn -> run_attempts(ctx) end)

    case Task.yield(task, cfg.total_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:returned, {:ok, body}}} ->
        {:ok, body, :atomics.get(ctx.counter, 1)}

      {:ok, {:returned, {:error, reason}}} ->
        {:error, reason, %{attempts: :atomics.get(ctx.counter, 1)}}

      {:ok, {:raised, kind, reason, stacktrace}} ->
        :erlang.raise(kind, reason, stacktrace)

      {:exit, reason} ->
        exit(reason)

      nil ->
        {:error, :timeout, %{attempts: :atomics.get(ctx.counter, 1)}}
    end
  end

  # A crash is re-raised in the caller with its stacktrace instead of reaching
  # the linked caller as an exit signal.
  defp run_attempts(ctx) do
    {:returned, do_post_with_budget(ctx, 0)}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  defp do_post_with_budget(ctx, attempt) do
    remaining_ms = ctx.deadline_ms - System.monotonic_time(:millisecond)

    if remaining_ms <= 0 do
      {:error, :timeout}
    else
      req_opts =
        Keyword.merge(ctx.cfg.req_options,
          json: ctx.payload,
          headers: [{"authorization", "Bearer #{ctx.cfg.api_token}"}],
          receive_timeout: min(ctx.cfg.receive_timeout, remaining_ms),
          # Fixed per config: Req starts a Finch pool for each distinct
          # connect_options, so the per-attempt remaining budget would leak pools.
          connect_options: [timeout: ctx.cfg.total_timeout],
          retry: false
        )

      :atomics.add(ctx.counter, 1, 1)
      result = Req.post(ctx.url, req_opts)
      maybe_retry_within_budget(result, ctx, attempt)
    end
  end

  defp maybe_retry_within_budget(result, ctx, attempt) do
    if attempt < ctx.cfg.max_retries and retryable_result?(result) do
      delay_ms = retry_delay_ms(result, attempt, ctx.cfg.retry_delay_ms)
      remaining_ms = ctx.deadline_ms - System.monotonic_time(:millisecond)
      retry_if_within_budget(result, ctx, attempt, delay_ms, remaining_ms)
    else
      decode_response(result)
    end
  end

  defp retry_if_within_budget(_result, ctx, attempt, delay_ms, remaining_ms)
       when delay_ms < remaining_ms do
    if delay_ms > 0, do: Process.sleep(delay_ms)
    do_post_with_budget(ctx, attempt + 1)
  end

  defp retry_if_within_budget(result, _ctx, _attempt, _delay_ms, _remaining_ms) do
    decode_response(result)
  end

  defp retryable_result?({:ok, %Req.Response{status: status}})
       when status in @retryable_statuses,
       do: true

  defp retryable_result?({:error, %Req.TransportError{}}), do: true
  defp retryable_result?(_other), do: false

  defp retry_delay_ms({:ok, %Req.Response{} = response}, attempt, base_delay_ms) do
    case parse_retry_after_ms(Req.Response.get_header(response, "retry-after")) do
      {:ok, ms} -> ms
      :error -> backoff_delay_ms(attempt, base_delay_ms)
    end
  end

  defp retry_delay_ms(_result, attempt, base_delay_ms),
    do: backoff_delay_ms(attempt, base_delay_ms)

  defp backoff_delay_ms(_attempt, 0), do: 0

  defp backoff_delay_ms(attempt, base_delay_ms) do
    min(base_delay_ms * Integer.pow(2, attempt), @max_retry_backoff_ms)
  end

  # Retry-After is delay-seconds or an HTTP-date; a date already past means
  # retry now.
  defp parse_retry_after_ms([raw | _rest]) when is_binary(raw) do
    trimmed = String.trim(raw)

    case Integer.parse(trimmed) do
      {seconds, ""} when seconds >= 0 -> {:ok, seconds * 1_000}
      {_seconds, _rest} -> :error
      :error -> parse_retry_after_date_ms(trimmed)
    end
  end

  defp parse_retry_after_ms(_headers), do: :error

  defp parse_retry_after_date_ms(raw) do
    case Req.Utils.parse_http_date(raw) do
      {:ok, retry_at} -> {:ok, max(DateTime.diff(retry_at, DateTime.utc_now(), :millisecond), 0)}
      {:error, _reason} -> :error
    end
  end

  defp decode_response({:ok, %Req.Response{status: status, body: body}})
       when status in 200..299 do
    unwrap_envelope(body)
  end

  defp decode_response({:ok, %Req.Response{status: status}}), do: {:error, {:http, status}}
  defp decode_response({:error, %Req.TransportError{reason: :timeout}}), do: {:error, :timeout}
  defp decode_response({:error, %Req.TransportError{}}), do: {:error, :transport}
  defp decode_response({:error, _reason}), do: {:error, :request_failed}

  defp unwrap_envelope(%{"success" => true, "result" => result}) when is_map(result),
    do: {:ok, result}

  defp unwrap_envelope(%{"success" => false, "errors" => errors}) when is_list(errors) do
    codes =
      Enum.flat_map(errors, fn
        %{"code" => code} when is_integer(code) -> [code]
        _other -> []
      end)

    {:error, {:cloudflare_error, codes}}
  end

  defp unwrap_envelope(_other), do: {:error, :invalid_response}

  defp parse_probabilities(%{"answers" => answers}, questions, field_by_question)
       when is_map(answers) do
    questions
    |> Map.keys()
    |> Enum.reduce_while({:ok, %{}}, fn id, {:ok, acc} ->
      case extract_noul_probability(answers[id]) do
        {:ok, probability} ->
          field = Map.fetch!(field_by_question, id)
          {:cont, {:ok, Map.put(acc, field, TypeSafeClient.error_probability(probability))}}

        :error ->
          {:halt, {:error, :invalid_response}}
      end
    end)
  end

  defp parse_probabilities(_body, _questions, _field_by_question),
    do: {:error, :invalid_response}

  defp extract_noul_probability(%{"noul" => p}) when is_number(p) and p >= 0 and p <= 1,
    do: {:ok, p}

  defp extract_noul_probability(%{"probability" => p}) when is_number(p) and p >= 0 and p <= 1,
    do: {:ok, p}

  defp extract_noul_probability(_other), do: :error

  defp response_model(%{"model" => model}, _fallback) when is_binary(model) and model != "",
    do: model

  defp response_model(_body, fallback), do: fallback

  defp normalize_usage(usage) when is_map(usage) do
    Map.take(usage, ["input_tokens", "output_tokens", "total_tokens"])
  end

  defp normalize_usage(_other), do: %{}

  defp resolve_base_url(nil), do: {:ok, @default_base_url}

  defp resolve_base_url(url) when is_binary(url) do
    case String.trim(url) do
      "" -> {:ok, @default_base_url}
      trimmed -> {:ok, String.trim_trailing(trimmed, "/")}
    end
  end

  defp resolve_base_url(_other), do: {:error, :invalid_base_url}

  defp resolve_threshold(nil), do: {:ok, @default_review_threshold}

  defp resolve_threshold(val) when is_number(val) and val >= 0 and val <= 1,
    do: {:ok, val / 1}

  defp resolve_threshold(_other), do: {:error, :invalid_configuration}

  defp require_non_empty(val, error) when is_binary(val) do
    case String.trim(val) do
      "" -> {:error, error}
      trimmed -> {:ok, trimmed}
    end
  end

  defp require_non_empty(_val, error), do: {:error, error}

  defp parse_int_opt(nil, default, _min, _error), do: {:ok, default}
  defp parse_int_opt("", default, _min, _error), do: {:ok, default}

  defp parse_int_opt(val, _default, min, _error) when is_integer(val) and val >= min,
    do: {:ok, val}

  defp parse_int_opt(val, _default, min, error) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {int, ""} when int >= min -> {:ok, int}
      _invalid -> {:error, error}
    end
  end

  defp parse_int_opt(_val, _default, _min, error), do: {:error, error}

  defp app_config, do: Application.get_env(:zaimu_tomo, :cloudflare, [])
end
