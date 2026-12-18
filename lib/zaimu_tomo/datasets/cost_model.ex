defmodule ZaimuTomo.Datasets.CostModel do
  @moduledoc """
  Pricing configuration, option validation, and per-attempt cost resolution for
  invoice automation economics.

  Explicitly distinguishes **known zero cost** (such as `0.0` recorded or
  configured, or zero attempts when a job never issued a request) from
  **unknown/unpriced** attempts (`priced?: false`), so missing telemetry is
  never mistaken for free inference.
  """

  @default_human_review_cost 1.0
  @default_escaped_error_cost 0.0
  @default_ocr_cost_per_page 0.0

  @type price_spec ::
          %{per_call: float()}
          | %{input_per_1m: float(), output_per_1m: float()}

  @type config :: %{
          human_review_cost: float(),
          human_amend_cost: float(),
          human_hourly_rate: float() | nil,
          human_review_minutes: float() | nil,
          escaped_error_cost: float(),
          ocr_cost_per_page: float(),
          extraction_cost: float() | nil,
          extraction_input_cost_per_1m: float() | nil,
          extraction_output_cost_per_1m: float() | nil,
          extraction_retry_cost: float() | nil,
          verification_cost: float() | nil,
          verification_input_cost_per_1m: float() | nil,
          verification_output_cost_per_1m: float() | nil,
          model_pricing: %{String.t() => price_spec()},
          calibrate_by: :f2 | :cost,
          rank_by: :f2 | :cost,
          min_recall: float() | nil,
          max_escaped_error_rate: float() | nil
        }

  @type attempt_record :: %{optional(String.t()) => term()}

  @doc "Returns the default cost model configuration."
  @spec default_config() :: config()
  def default_config do
    %{
      human_review_cost: @default_human_review_cost,
      human_amend_cost: @default_human_review_cost,
      human_hourly_rate: nil,
      human_review_minutes: nil,
      escaped_error_cost: @default_escaped_error_cost,
      ocr_cost_per_page: @default_ocr_cost_per_page,
      extraction_cost: nil,
      extraction_input_cost_per_1m: nil,
      extraction_output_cost_per_1m: nil,
      extraction_retry_cost: nil,
      verification_cost: nil,
      verification_input_cost_per_1m: nil,
      verification_output_cost_per_1m: nil,
      model_pricing: %{},
      calibrate_by: :f2,
      rank_by: :f2,
      min_recall: nil,
      max_escaped_error_rate: nil
    }
  end

  @doc """
  Parses and validates cost model options from keyword lists or maps.

  Supports direct `:human_review_cost` or `:human_hourly_rate` +
  `:human_review_minutes`, per-model pricing (`:model_pricing` map or repeatable
  `:model_price` strings such as `"clef-2=0.0003"` or `"gemini=0.30/2.50"`),
  extraction/OCR/verification fallbacks, and `:calibrate_by` / `:rank_by`
  policies (`:f2` or `:cost`).
  """
  @spec parse_config(keyword() | map()) :: {:ok, config()} | {:error, term()}
  def parse_config(opts \\ [])

  def parse_config(%{} = config) do
    if Map.has_key?(config, :human_review_cost) and Map.has_key?(config, :model_pricing) and
         Map.has_key?(config, :calibrate_by) do
      {:ok, config}
    else
      config |> Map.to_list() |> parse_config()
    end
  end

  def parse_config(opts) when is_list(opts) do
    case Keyword.get(opts, :cost_model) do
      %{} = existing -> parse_config(existing)
      nil -> build_config(opts)
      other -> {:error, {:invalid_cost_model, other}}
    end
  end

  def parse_config(other), do: {:error, {:invalid_cost_model, other}}

  @doc """
  Parses one model pricing specification string:

    * `"KEY=PER_CALL"` (e.g. `"clef-2=0.0003"`) — fixed USD per call.
    * `"KEY=IN_PER_1M/OUT_PER_1M"` (e.g. `"gemini-decision-2=0.30/2.50"`) —
      USD per 1M input tokens and USD per 1M output tokens.
  """
  @spec parse_model_price(String.t()) :: {:ok, {String.t(), price_spec()}} | {:error, term()}
  def parse_model_price(raw) when is_binary(raw) do
    case String.split(raw, "=", parts: 2) do
      [key_raw, price_raw] ->
        key = normalize_price_key(key_raw)

        if key == "" do
          {:error, {:invalid_model_price, raw}}
        else
          parse_price_spec(key, String.trim(price_raw), raw)
        end

      _other ->
        {:error, {:invalid_model_price, raw}}
    end
  end

  def parse_model_price(other), do: {:error, {:invalid_model_price, other}}

  @doc "Extracts a numeric non-negative USD cost from a provider `usage` map when present."
  @spec usage_cost(map() | nil) :: float() | nil
  def usage_cost(%{"total_cost" => cost}) when is_number(cost) and cost >= 0, do: cost / 1
  def usage_cost(%{total_cost: cost}) when is_number(cost) and cost >= 0, do: cost / 1

  def usage_cost(%{"cost" => %{"total" => cost}}) when is_number(cost) and cost >= 0,
    do: cost / 1

  def usage_cost(%{cost: %{total: cost}}) when is_number(cost) and cost >= 0, do: cost / 1
  def usage_cost(%{"cost" => cost}) when is_number(cost) and cost >= 0, do: cost / 1
  def usage_cost(%{cost: cost}) when is_number(cost) and cost >= 0, do: cost / 1
  def usage_cost(_other), do: nil

  @doc """
  Resolves LLM costs across a list of per-attempt records for one stage.

  Returns `{initial_cost, retry_cost, all_attempts_priced?}`.
  Zero attempts (`[]`) resolves to `{0.0, 0.0, true}` because no billable call
  occurred. When `retry_override` is non-nil (for example `extraction_retry_cost`),
  it prices retry attempts (`attempts 2..N`) while leaving attempt 1 and OCR
  charges untouched.
  """
  @spec resolve_attempts_cost([attempt_record()], map(), config()) ::
          {float(), float(), boolean()}
  def resolve_attempts_cost([], _stage_opts, _config), do: {0.0, 0.0, true}

  def resolve_attempts_cost([initial | retries], stage_opts, config) do
    override = find_model_price(stage_opts.price_keys, config.model_pricing)
    {init_cost, init_priced?} = price_attempt(initial, override, stage_opts)

    {retry_cost, retries_priced?} =
      case stage_opts[:retry_override] do
        val when is_number(val) and val >= 0 ->
          {length(retries) * (val / 1), true}

        _nil ->
          price_retries(retries, override, stage_opts)
      end

    {init_cost, retry_cost, init_priced? and retries_priced?}
  end

  defp price_retries(retries, override, stage_opts) do
    Enum.reduce(retries, {0.0, true}, fn attempt, {sum, all_priced?} ->
      {cost, priced?} = price_attempt(attempt, override, stage_opts)
      {sum + cost, all_priced? and priced?}
    end)
  end

  defp price_attempt(attempt, override, stage_opts) do
    usage = fetch_field(attempt, :usage)
    recorded = numeric_non_neg(fetch_field(attempt, :cost)) || usage_cost(usage)

    case override do
      %{per_call: per_call} ->
        {per_call, true}

      %{input_per_1m: in_rate, output_per_1m: out_rate} ->
        price_from_tokens(usage, in_rate, out_rate)

      nil ->
        price_attempt_without_override(recorded, usage, stage_opts)
    end
  end

  defp price_attempt_without_override(recorded, _usage, _stage_opts) when is_number(recorded),
    do: {recorded, true}

  defp price_attempt_without_override(nil, usage, stage_opts) do
    cond do
      token_rates_configured?(stage_opts.fallback_in_1m, stage_opts.fallback_out_1m) ->
        price_from_tokens(
          usage,
          stage_opts.fallback_in_1m || 0.0,
          stage_opts.fallback_out_1m || 0.0
        )

      is_number(stage_opts.fallback_per_call) ->
        {stage_opts.fallback_per_call, true}

      true ->
        {0.0, false}
    end
  end

  defp price_from_tokens(usage, in_rate, out_rate) do
    case extract_tokens(usage) do
      {in_tok, out_tok} -> {(in_tok * in_rate + out_tok * out_rate) / 1_000_000.0, true}
      nil -> {0.0, false}
    end
  end

  @doc "Extracts `{input_tokens, output_tokens}` as floats when at least one count is present."
  @spec extract_tokens(map() | nil) :: {float(), float()} | nil
  def extract_tokens(usage) when is_map(usage) do
    in_tok =
      numeric_non_neg(
        fetch_field(usage, :input_tokens) ||
          fetch_field(usage, :prompt_tokens) ||
          fetch_field(usage, :input)
      )

    out_tok =
      numeric_non_neg(
        fetch_field(usage, :output_tokens) ||
          fetch_field(usage, :completion_tokens) ||
          fetch_field(usage, :output)
      )

    if is_nil(in_tok) and is_nil(out_tok), do: nil, else: {in_tok || 0.0, out_tok || 0.0}
  end

  def extract_tokens(_other), do: nil

  @doc "Normalizes candidate pricing lookup keys (label, provider:model, model, role)."
  @spec model_price_keys([String.t() | nil]) :: [String.t()]
  def model_price_keys(candidates) do
    candidates
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.map(&normalize_price_key/1)
    |> Enum.uniq()
  end

  @doc "Formats a concise one-line summary of the active cost model assumptions."
  @spec format_assumptions(config()) :: String.t()
  def format_assumptions(config) do
    (human_assumption_parts(config) ++
       stage_assumption_parts(config) ++
       calibration_assumption_parts(config))
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end

  @doc "Converts a `config` map into a JSON-encodable string-key map."
  @spec config_to_json(config()) :: map()
  def config_to_json(config) do
    %{
      "human_review_cost" => config.human_review_cost,
      "human_amend_cost" => config.human_amend_cost,
      "human_hourly_rate" => config.human_hourly_rate,
      "human_review_minutes" => config.human_review_minutes,
      "escaped_error_cost" => config.escaped_error_cost,
      "ocr_cost_per_page" => config.ocr_cost_per_page,
      "extraction_cost" => config.extraction_cost,
      "extraction_input_cost_per_1m" => config.extraction_input_cost_per_1m,
      "extraction_output_cost_per_1m" => config.extraction_output_cost_per_1m,
      "extraction_retry_cost" => config.extraction_retry_cost,
      "verification_cost" => config.verification_cost,
      "verification_input_cost_per_1m" => config.verification_input_cost_per_1m,
      "verification_output_cost_per_1m" => config.verification_output_cost_per_1m,
      "model_pricing" =>
        Map.new(config.model_pricing, fn {k, spec} ->
          {k, Map.new(spec, fn {sk, sv} -> {Atom.to_string(sk), sv} end)}
        end),
      "calibrate_by" => Atom.to_string(config.calibrate_by),
      "rank_by" => Atom.to_string(config.rank_by),
      "min_recall" => config.min_recall,
      "max_escaped_error_rate" => config.max_escaped_error_rate
    }
  end

  # --- Option parsing ---

  defp build_config(opts) do
    with {:ok, {human_review_cost, hourly_rate, review_minutes}} <- resolve_human_cost(opts),
         {:ok, human_amend_cost} <-
           parse_non_neg_float(
             Keyword.get(opts, :human_amend_cost),
             human_review_cost,
             :invalid_human_amend_cost
           ),
         {:ok, escaped_error_cost} <-
           parse_non_neg_float(
             Keyword.get(opts, :escaped_error_cost),
             @default_escaped_error_cost,
             :invalid_escaped_error_cost
           ),
         {:ok, ocr_cost_per_page} <-
           parse_non_neg_float(
             Keyword.get(opts, :ocr_cost_per_page),
             @default_ocr_cost_per_page,
             :invalid_ocr_cost_per_page
           ),
         {:ok, extraction_rates} <- parse_extraction_rates(opts),
         {:ok, verification_rates} <- parse_verification_rates(opts),
         {:ok, model_pricing} <- parse_model_pricing(opts),
         {:ok, calibrate_by} <- parse_objective(Keyword.get(opts, :calibrate_by), :calibrate_by),
         {:ok, rank_by} <- parse_objective(Keyword.get(opts, :rank_by), :rank_by),
         {:ok, min_recall} <- parse_optional_prob(Keyword.get(opts, :min_recall), :min_recall),
         {:ok, max_escaped_error_rate} <-
           parse_optional_prob(
             Keyword.get(opts, :max_escaped_error_rate),
             :max_escaped_error_rate
           ),
         :ok <-
           validate_cost_calibration(
             calibrate_by,
             escaped_error_cost,
             min_recall,
             max_escaped_error_rate
           ) do
      {:ok,
       extraction_rates
       |> Map.merge(verification_rates)
       |> Map.merge(%{
         human_review_cost: human_review_cost,
         human_amend_cost: human_amend_cost,
         human_hourly_rate: hourly_rate,
         human_review_minutes: review_minutes,
         escaped_error_cost: escaped_error_cost,
         ocr_cost_per_page: ocr_cost_per_page,
         model_pricing: model_pricing,
         calibrate_by: calibrate_by,
         rank_by: rank_by,
         min_recall: min_recall,
         max_escaped_error_rate: max_escaped_error_rate
       })}
    end
  end

  defp parse_extraction_rates(opts) do
    with {:ok, ext_cost} <-
           parse_optional_non_neg_float(
             Keyword.get(opts, :extraction_cost),
             :invalid_extraction_cost
           ),
         {:ok, ext_in} <-
           parse_optional_non_neg_float(
             Keyword.get(opts, :extraction_input_cost_per_1m),
             :invalid_extraction_input_cost_per_1m
           ),
         {:ok, ext_out} <-
           parse_optional_non_neg_float(
             Keyword.get(opts, :extraction_output_cost_per_1m),
             :invalid_extraction_output_cost_per_1m
           ),
         {:ok, ext_retry} <-
           parse_optional_non_neg_float(
             Keyword.get(opts, :extraction_retry_cost),
             :invalid_extraction_retry_cost
           ) do
      {:ok,
       %{
         extraction_cost: ext_cost,
         extraction_input_cost_per_1m: ext_in,
         extraction_output_cost_per_1m: ext_out,
         extraction_retry_cost: ext_retry
       }}
    end
  end

  defp parse_verification_rates(opts) do
    with {:ok, verif_cost} <-
           parse_optional_non_neg_float(
             Keyword.get(opts, :verification_cost),
             :invalid_verification_cost
           ),
         {:ok, verif_in} <-
           parse_optional_non_neg_float(
             Keyword.get(opts, :verification_input_cost_per_1m),
             :invalid_verification_input_cost_per_1m
           ),
         {:ok, verif_out} <-
           parse_optional_non_neg_float(
             Keyword.get(opts, :verification_output_cost_per_1m),
             :invalid_verification_output_cost_per_1m
           ) do
      {:ok,
       %{
         verification_cost: verif_cost,
         verification_input_cost_per_1m: verif_in,
         verification_output_cost_per_1m: verif_out
       }}
    end
  end

  defp resolve_human_cost(opts) do
    direct = Keyword.get(opts, :human_review_cost)
    rate = Keyword.get(opts, :human_hourly_rate)
    minutes = Keyword.get(opts, :human_review_minutes)

    cond do
      not is_nil(direct) and (not is_nil(rate) or not is_nil(minutes)) ->
        {:error, :conflicting_human_review_cost}

      not is_nil(direct) ->
        with {:ok, cost} <- parse_non_neg_float(direct, nil, :invalid_human_review_cost) do
          {:ok, {cost, nil, nil}}
        end

      is_nil(rate) != is_nil(minutes) ->
        {:error, :incomplete_human_rate_config}

      not is_nil(rate) and not is_nil(minutes) ->
        with {:ok, r} <- parse_non_neg_float(rate, nil, :invalid_human_hourly_rate),
             {:ok, m} <- parse_non_neg_float(minutes, nil, :invalid_human_review_minutes) do
          {:ok, {Float.round(r * m / 60.0, 6), r, m}}
        end

      true ->
        {:ok, {@default_human_review_cost, nil, nil}}
    end
  end

  defp parse_model_pricing(opts) do
    map_entries = Keyword.get(opts, :model_pricing, %{})
    cli_entries = Keyword.get_values(opts, :model_price)

    with {:ok, base} <- normalize_model_pricing_map(map_entries) do
      merge_cli_model_prices(cli_entries, base)
    end
  end

  defp merge_cli_model_prices(entries, base) do
    Enum.reduce_while(entries, {:ok, base}, fn raw, {:ok, acc} ->
      case parse_model_price(raw) do
        {:ok, {key, spec}} -> {:cont, {:ok, Map.put(acc, key, spec)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp normalize_model_pricing_map(nil), do: {:ok, %{}}

  defp normalize_model_pricing_map(map) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      key = k |> to_string() |> normalize_price_key()

      case normalize_price_entry(key, v) do
        {:ok, spec} when key != "" -> {:cont, {:ok, Map.put(acc, key, spec)}}
        _ -> {:halt, {:error, {:invalid_model_price, {k, v}}}}
      end
    end)
  end

  defp normalize_model_pricing_map(other), do: {:error, {:invalid_model_pricing, other}}

  defp normalize_price_entry(_key, val) when is_number(val) and val >= 0,
    do: {:ok, %{per_call: val / 1}}

  defp normalize_price_entry(_key, %{per_call: val}) when is_number(val) and val >= 0,
    do: {:ok, %{per_call: val / 1}}

  defp normalize_price_entry(_key, %{input_per_1m: in_r, output_per_1m: out_r})
       when is_number(in_r) and in_r >= 0 and is_number(out_r) and out_r >= 0,
       do: {:ok, %{input_per_1m: in_r / 1, output_per_1m: out_r / 1}}

  defp normalize_price_entry(key, raw) when is_binary(raw) do
    case parse_price_spec(key, String.trim(raw), "#{key}=#{raw}") do
      {:ok, {_k, spec}} -> {:ok, spec}
      error -> error
    end
  end

  defp normalize_price_entry(_key, _other), do: :error

  defp parse_price_spec(key, spec_str, raw) do
    case String.split(spec_str, "/", parts: 2) do
      [single] ->
        case parse_float(single) do
          {:ok, val} when val >= 0 -> {:ok, {key, %{per_call: val}}}
          _ -> {:error, {:invalid_model_price, raw}}
        end

      [in_str, out_str] ->
        with {:ok, in_rate} when in_rate >= 0 <- parse_float(in_str),
             {:ok, out_rate} when out_rate >= 0 <- parse_float(out_str) do
          {:ok, {key, %{input_per_1m: in_rate, output_per_1m: out_rate}}}
        else
          _ -> {:error, {:invalid_model_price, raw}}
        end
    end
  end

  defp parse_objective(nil, _field), do: {:ok, :f2}
  defp parse_objective(:f2, _field), do: {:ok, :f2}
  defp parse_objective(:cost, _field), do: {:ok, :cost}

  defp parse_objective(val, field) when is_binary(val) do
    case val |> String.trim() |> String.downcase() do
      "" -> {:ok, :f2}
      "f2" -> {:ok, :f2}
      "cost" -> {:ok, :cost}
      _ -> {:error, {invalid_field_error(field), val}}
    end
  end

  defp parse_objective(other, field), do: {:error, {invalid_field_error(field), other}}

  defp validate_cost_calibration(:f2, _escaped, _min_recall, _max_escaped), do: :ok

  defp validate_cost_calibration(:cost, escaped, min_recall, max_escaped) do
    if escaped > 0.0 or not is_nil(min_recall) or not is_nil(max_escaped) do
      :ok
    else
      {:error, :unconstrained_cost_calibration}
    end
  end

  defp parse_non_neg_float(nil, default, _err), do: {:ok, default}

  defp parse_non_neg_float(val, _default, _err) when is_number(val) and val >= 0,
    do: {:ok, val / 1}

  defp parse_non_neg_float(val, _default, err) when is_binary(val) do
    case parse_float(val) do
      {:ok, num} when num >= 0 -> {:ok, num}
      _ -> {:error, {err, val}}
    end
  end

  defp parse_non_neg_float(other, _default, err), do: {:error, {err, other}}

  defp parse_optional_non_neg_float(nil, _err), do: {:ok, nil}
  defp parse_optional_non_neg_float(val, err), do: parse_non_neg_float(val, nil, err)

  defp parse_optional_prob(nil, _field), do: {:ok, nil}

  defp parse_optional_prob(val, _field) when is_number(val) and val >= 0 and val <= 1,
    do: {:ok, val / 1}

  defp parse_optional_prob(val, field) when is_binary(val) do
    case parse_float(val) do
      {:ok, num} when num >= 0 and num <= 1 -> {:ok, num}
      _ -> {:error, {invalid_field_error(field), val}}
    end
  end

  defp parse_optional_prob(other, field), do: {:error, {invalid_field_error(field), other}}

  defp invalid_field_error(:calibrate_by), do: :invalid_calibrate_by
  defp invalid_field_error(:rank_by), do: :invalid_rank_by
  defp invalid_field_error(:min_recall), do: :invalid_min_recall
  defp invalid_field_error(:max_escaped_error_rate), do: :invalid_max_escaped_error_rate

  defp parse_float(raw) when is_binary(raw) do
    case Float.parse(String.trim(raw)) do
      {val, ""} -> {:ok, val}
      _ -> :error
    end
  end

  defp find_model_price(keys, model_pricing) do
    Enum.find_value(keys, fn key -> Map.get(model_pricing, key) end)
  end

  defp normalize_price_key(key) when is_binary(key), do: key |> String.trim() |> String.downcase()

  defp token_rates_configured?(in_rate, out_rate),
    do: not is_nil(in_rate) or not is_nil(out_rate)

  defp fetch_field(map, key) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp numeric_non_neg(val) when is_number(val) and val >= 0, do: val / 1
  defp numeric_non_neg(_val), do: nil

  defp human_assumption_parts(config) do
    [
      "human_review=#{format_usd(config.human_review_cost, 2)}",
      maybe_label(
        abs(config.human_amend_cost - config.human_review_cost) > 1.0e-9,
        fn -> "human_amend=#{format_usd(config.human_amend_cost, 2)}" end
      ),
      maybe_label(
        config.escaped_error_cost > 0.0,
        fn -> "escaped_error=#{format_usd(config.escaped_error_cost, 2)}" end
      )
    ]
  end

  defp stage_assumption_parts(config) do
    [
      maybe_label(config.ocr_cost_per_page > 0.0, fn ->
        "ocr=#{format_usd(config.ocr_cost_per_page, 4)}/page"
      end),
      maybe_label(not is_nil(config.extraction_cost), fn ->
        "extraction=#{format_usd(config.extraction_cost, 4)}/inv"
      end),
      maybe_label(not is_nil(config.verification_cost), fn ->
        "verification=#{format_usd(config.verification_cost, 4)}/call"
      end),
      maybe_label(map_size(config.model_pricing) > 0, fn ->
        "model_prices=#{map_size(config.model_pricing)}"
      end)
    ]
  end

  defp calibration_assumption_parts(config) do
    [
      maybe_label(config.calibrate_by == :cost, fn -> "calibrate_by=cost" end),
      maybe_label(not is_nil(config.min_recall), fn ->
        "min_recall=#{format_pct_val(config.min_recall)}"
      end),
      maybe_label(not is_nil(config.max_escaped_error_rate), fn ->
        "max_escaped=#{format_pct_val(config.max_escaped_error_rate)}"
      end)
    ]
  end

  defp maybe_label(true, fun), do: fun.()
  defp maybe_label(false, _fun), do: nil

  defp format_pct_val(val), do: :erlang.float_to_binary(val * 100.0, decimals: 1) <> "%"

  defp format_usd(val, decimals) when is_number(val),
    do: "$" <> :erlang.float_to_binary(val / 1, decimals: decimals)
end
