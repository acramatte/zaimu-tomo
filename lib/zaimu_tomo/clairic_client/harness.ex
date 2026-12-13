defmodule ZaimuTomo.ClairicClient.Harness do
  @moduledoc """
  Deterministic Elixir post-processing harness for `ZaimuTomo.ClairicClient`.

  Keeps Clairic focused on narrow, literal single-field extraction and executes
  application rules in code:

    * **Currency resolution (`currency_hint`):** Falls back to `currency_hint`
      when no currency is printed on the grand total (`nil` or high `p_null`),
      and breaks multi-currency ties in favor of `currency_hint` only when the
      hint currency appears with a monetary amount outside share-capital legal
      footers.
    * **European dot-date swap guard (`invoice_date`):** Detects unambiguous
      `DD.MM.YYYY` / `DD.MM.YY` dates in `ocr_markdown` that were parsed as
      `MM.DD.YYYY` (`day <= 12`, `month <= 12`, `day != month`) and flips them
      only when the unswapped date is absent from the document.
    * **Calibrated `p_null` guess recovery (`invoice_number`):** Optionally
      promotes Clairic's `guess` when `value` is `nil` and `p_null` falls at or
      below a dataset-calibrated threshold (and confidence meets the floor).

  All metadata emitted into `fields` is strictly non-PII (static resolution
  labels, booleans, and numeric scores); raw OCR excerpts and guesses are never
  written into `fields`.
  """

  @default_currency_p_null_threshold 0.5
  @default_currency_tiebreak_confidence 0.9
  @default_invoice_number_min_confidence 0.5

  @share_capital_regex ~r/\b(?:aktienkapital|stammkapital|share\s+capital|capital[\s-]actions?|gesellschaftskapital|grundkapital)\b/iu

  @total_line_regex ~r/\b(?:total|gesamt(?:betrag|summe)?|endbetrag|rechnungsbetrag|montant\s+(?:total|ttc|à\s+payer)|grand\s+total|amount\s+due|zu\s+zahlen|summe|betrag|subtotal|ttc|inkl\.?\s*mwst)\b/iu

  @currency_tokens %{
    "CHF" => ~r/(?:\bCHF\b|\bSFr\.?|\bFr\.(?=\s*\d)|\d\s*Fr\.)/iu,
    "EUR" => ~r/(?:\bEUR\b|€)/iu,
    "USD" => ~r/(?:\bUSD\b|US\$)/iu,
    "GBP" => ~r/(?:\bGBP\b|£)/iu
  }

  @month_names %{
    1 => ~w(january jan januar jänner janvier gennaio),
    2 => ~w(february feb februar février fevrier febbraio),
    3 => ~w(march mar märz maerz mars marzo),
    4 => ~w(april apr avril aprile),
    5 => ~w(may mai maggio),
    6 => ~w(june jun juni juin giugno),
    7 => ~w(july jul juli juillet luglio),
    8 => ~w(august aug août aout agosto),
    9 => ~w(september sep sept septembre settembre),
    10 => ~w(october oct oktober okt octobre ottobre),
    11 => ~w(november nov novembre),
    12 => ~w(december dec dezember dez décembre decembre dicembre)
  }

  @type harness_opts :: %{
          currency_p_null_threshold: float(),
          currency_tiebreak_confidence: float(),
          invoice_number_p_null_threshold: float() | nil,
          invoice_number_min_confidence: float()
        }

  @doc "Returns default harness option values."
  @spec defaults() :: harness_opts()
  def defaults do
    %{
      currency_p_null_threshold: @default_currency_p_null_threshold,
      currency_tiebreak_confidence: @default_currency_tiebreak_confidence,
      invoice_number_p_null_threshold: nil,
      invoice_number_min_confidence: @default_invoice_number_min_confidence
    }
  end

  @doc """
  Applies deterministic post-processing rules to Clairic's mapped attributes
  and non-PII field metadata.

  Returns `{resolved_attrs, updated_fields_meta, interventions}` where
  `interventions` is a list of static non-PII rule identifiers that fired.
  """
  @spec apply(map(), map(), map(), String.t(), String.t(), harness_opts()) ::
          {map(), map(), [String.t()]}
  def apply(attrs, fields_meta, guesses, markdown, currency_hint, opts \\ defaults())
      when is_map(attrs) and is_map(fields_meta) and is_map(guesses) and is_binary(markdown) and
             is_binary(currency_hint) and is_map(opts) do
    {attrs, fields_meta, interventions} =
      {attrs, fields_meta, []}
      |> resolve_currency(markdown, currency_hint, opts)
      |> resolve_invoice_date(markdown)
      |> resolve_invoice_number(guesses, opts)

    {attrs, fields_meta, Enum.reverse(interventions)}
  end

  @doc """
  Applies `invoice_number` `p_null` guess recovery to a single answer given a
  threshold and minimum confidence. Exposed so offline calibration sweeps in
  `ZaimuTomo.Datasets.ClairicEval` share the exact same decision rule.
  """
  @spec recover_invoice_number_guess?(
          String.t() | nil,
          String.t() | nil,
          number() | nil,
          number() | nil,
          number() | nil,
          number()
        ) :: boolean()
  def recover_invoice_number_guess?(
        current_value,
        guess,
        p_null,
        confidence,
        p_null_threshold,
        min_confidence \\ @default_invoice_number_min_confidence
      )

  def recover_invoice_number_guess?(
        nil,
        guess,
        p_null,
        confidence,
        p_null_threshold,
        min_confidence
      )
      when is_binary(guess) and is_number(p_null) and is_number(p_null_threshold) and
             is_number(min_confidence) do
    String.trim(guess) != "" and
      p_null <= p_null_threshold and
      (is_nil(confidence) or (is_number(confidence) and confidence >= min_confidence))
  end

  def recover_invoice_number_guess?(
        _current_value,
        _guess,
        _p_null,
        _confidence,
        _p_null_threshold,
        _min_confidence
      ),
      do: false

  # ---------------------------------------------------------------------------
  # Currency resolution
  # ---------------------------------------------------------------------------

  defp resolve_currency({attrs, meta, interventions}, markdown, currency_hint, opts) do
    hint = normalize_iso_currency(currency_hint)
    current = attrs["currency"]
    currency_meta = Map.get(meta, "currency", %{})
    p_null = Map.get(currency_meta, "p_null")
    confidence = Map.get(currency_meta, "confidence")

    cond do
      is_nil(hint) ->
        {attrs, put_resolution(meta, "currency", "extracted"), interventions}

      is_nil(current) or
          (is_number(p_null) and p_null >= opts.currency_p_null_threshold) ->
        {
          Map.put(attrs, "currency", hint),
          put_resolution(meta, "currency", "hint_fallback"),
          ["currency:hint_fallback" | interventions]
        }

      should_tiebreak_currency?(current, hint, markdown, confidence, opts) ->
        {
          Map.put(attrs, "currency", hint),
          put_resolution(meta, "currency", "hint_tiebreak"),
          ["currency:hint_tiebreak" | interventions]
        }

      true ->
        {attrs, put_resolution(meta, "currency", "extracted"), interventions}
    end
  end

  defp should_tiebreak_currency?(current, hint, markdown, confidence, opts)
       when is_binary(current) do
    normalized_current = normalize_iso_currency(current)

    not is_nil(normalized_current) and
      normalized_current != hint and
      hint_present_with_amount?(markdown, hint) and
      (low_confidence?(confidence, opts.currency_tiebreak_confidence) or
         hint_present_on_total_line?(markdown, hint))
  end

  defp should_tiebreak_currency?(_current, _hint, _markdown, _confidence, _opts), do: false

  defp low_confidence?(confidence, threshold) when is_number(confidence),
    do: confidence < threshold

  defp low_confidence?(_confidence, _threshold), do: false

  defp hint_present_with_amount?(markdown, hint) do
    token_regex = currency_token_regex(hint)

    markdown
    |> String.split("\n")
    |> Enum.any?(fn line ->
      not Regex.match?(@share_capital_regex, line) and
        Regex.match?(token_regex, line) and
        line_has_amount?(line)
    end)
  end

  defp hint_present_on_total_line?(markdown, hint) do
    token_regex = currency_token_regex(hint)

    markdown
    |> String.split("\n")
    |> Enum.any?(fn line ->
      not Regex.match?(@share_capital_regex, line) and
        Regex.match?(@total_line_regex, line) and
        Regex.match?(token_regex, line) and
        line_has_amount?(line)
    end)
  end

  defp currency_token_regex(code) do
    Map.get(@currency_tokens, code) || ~r/\b#{Regex.escape(code)}\b/iu
  end

  defp line_has_amount?(line) do
    Regex.match?(~r/(?:^|[^\d])\d{1,3}(?:[',\s]\d{3})*(?:[.,]\d{2})(?:[^\d]|$)/, line) or
      Regex.match?(~r/(?:^|[^\d])\d+[.,]\d{2}(?:[^\d]|$)/, line)
  end

  defp normalize_iso_currency(value) when is_binary(value) do
    trimmed = value |> String.trim() |> String.upcase()
    if trimmed =~ ~r/\A[A-Z]{3}\z/, do: trimmed, else: nil
  end

  defp normalize_iso_currency(_value), do: nil

  # ---------------------------------------------------------------------------
  # European DD.MM.YYYY dot-date swap guard
  # ---------------------------------------------------------------------------

  defp resolve_invoice_date({attrs, meta, interventions}, markdown) do
    case attrs["invoice_date"] do
      date_str when is_binary(date_str) ->
        case maybe_fix_swapped_dot_date(date_str, markdown) do
          {:fixed, corrected} ->
            {
              Map.put(attrs, "invoice_date", corrected),
              put_resolution(meta, "invoice_date", "dd_mm_dot_fix"),
              ["invoice_date:dd_mm_dot_fix" | interventions]
            }

          :keep ->
            {attrs, put_resolution(meta, "invoice_date", "extracted"), interventions}
        end

      _other ->
        {attrs, put_resolution(meta, "invoice_date", "extracted"), interventions}
    end
  end

  defp maybe_fix_swapped_dot_date(date_str, markdown) do
    with {:ok, %Date{year: year, month: month, day: day}} <- Date.from_iso8601(date_str),
         true <- month <= 12 and day <= 12 and month != day,
         false <- unswapped_date_in_markdown?(markdown, year, month, day),
         true <- dot_date_in_markdown?(markdown, month, day, year),
         {:ok, flipped} <- Date.new(year, day, month) do
      {:fixed, Date.to_iso8601(flipped)}
    else
      _ -> :keep
    end
  end

  defp unswapped_date_in_markdown?(markdown, year, month, day) do
    iso = Date.new!(year, month, day) |> Date.to_iso8601()

    String.contains?(markdown, iso) or
      dot_date_in_markdown?(markdown, day, month, year) or
      named_month_date_in_markdown?(markdown, year, month, day)
  end

  defp dot_date_in_markdown?(markdown, day, month, year) do
    d_pat = day_or_month_pattern(day)
    m_pat = day_or_month_pattern(month)
    y4 = Integer.to_string(year)
    y2 = rem(year, 100) |> Integer.to_string() |> String.pad_leading(2, "0")

    Regex.match?(
      ~r/(?<!\d)#{d_pat}\.#{m_pat}\.(?:#{y4}|#{y2})(?!\d)/,
      markdown
    )
  end

  defp named_month_date_in_markdown?(markdown, year, month, day) do
    names = Map.fetch!(@month_names, month) |> Enum.join("|")
    d_pat = day_or_month_pattern(day)
    y4 = Integer.to_string(year)

    Regex.match?(
      ~r/(?<!\d)#{d_pat}\.?\s+(?:#{names})\.?\s+#{y4}(?!\d)|(?:#{names})\.?\s+#{d_pat}(?:st|nd|rd|th)?,?\s+#{y4}(?!\d)/iu,
      markdown
    )
  end

  defp day_or_month_pattern(n) when n < 10, do: "0?#{n}"
  defp day_or_month_pattern(n), do: Integer.to_string(n)

  # ---------------------------------------------------------------------------
  # Invoice number p_null guess recovery
  # ---------------------------------------------------------------------------

  defp resolve_invoice_number({attrs, meta, interventions}, guesses, opts) do
    current = attrs["invoice_number"]
    guess = Map.get(guesses, "invoice_number")
    field_meta = Map.get(meta, "invoice_number", %{})
    p_null = Map.get(field_meta, "p_null")
    confidence = Map.get(field_meta, "confidence")

    if recover_invoice_number_guess?(
         current,
         guess,
         p_null,
         confidence,
         opts.invoice_number_p_null_threshold,
         opts.invoice_number_min_confidence
       ) do
      {
        Map.put(attrs, "invoice_number", String.trim(guess)),
        put_resolution(meta, "invoice_number", "p_null_guess_recovery"),
        ["invoice_number:p_null_guess_recovery" | interventions]
      }
    else
      {attrs, put_resolution(meta, "invoice_number", "extracted"), interventions}
    end
  end

  defp put_resolution(meta, field, resolution) do
    Map.update(meta, field, %{"resolution" => resolution}, &Map.put(&1, "resolution", resolution))
  end
end
