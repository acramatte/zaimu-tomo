defmodule ZaimuTomo.Statements.CsvStatement do
  @moduledoc """
  Reads a bank's CSV export directly into a `ParsedStatement.page()`, skipping
  OCR and the LLM extractor.

  - A running-balance column is required because CSV exports omit header
    opening and closing balances; chaining balances chronologically (using a
    timestamp when rows share one date) derives both and catches dropped rows.
  - `original_amount` / `original_currency` are kept only when that currency
    differs from the statement currency (exports like Wise's populate
    `Exchange To` even on conversions into the account's own currency).
  - Failure codes record only 1-based row numbers, missing column keys, and
    matched `@columns` headers so cell values never enter Postgres or logs.
  """

  alias ZaimuTomo.Currency
  alias ZaimuTomo.Statements.ParsedStatement

  @columns [
    date: [
      "date",
      "booking date",
      "transaction date",
      "posting date",
      "buchungsdatum",
      "buchungstag",
      "datum",
      "date comptable",
      "date de comptabilisation",
      "date de transaction"
    ],
    value_date: ["value date", "valuta", "valutadatum", "valuta datum", "date de valeur"],
    time: ["date time", "datetime", "timestamp", "time", "zeit", "uhrzeit", "heure"],
    description: [
      "description",
      "details",
      "text",
      "buchungstext",
      "avisierungstext",
      "beschreibung",
      "verwendungszweck",
      "libelle",
      "texte"
    ],
    amount: ["amount", "betrag", "montant"],
    debit: ["debit", "debit amount", "belastung", "lastschrift", "soll"],
    credit: ["credit", "credit amount", "gutschrift", "haben"],
    balance: ["running balance", "balance", "saldo", "solde"],
    currency: ["currency", "wahrung", "devise", "monnaie"],
    original_amount: [
      "original amount",
      "foreign amount",
      "amount in original currency",
      "exchange to amount",
      "originalbetrag",
      "fremdwahrungsbetrag",
      "betrag in originalwahrung",
      "montant original",
      "montant d'origine",
      "montant en devise"
    ],
    original_currency: [
      "original currency",
      "foreign currency",
      "exchange to",
      "originalwahrung",
      "fremdwahrung",
      "devise originale",
      "devise d'origine"
    ]
  ]

  @labels %{
    "date" => "date",
    "description" => "description",
    "amount" => "amount (or debit and credit)",
    "balance" => "running balance"
  }

  @kinds %{
    "date" => "is not a date like 2026-10-03 or 03.10.2026",
    "number" => "is not an amount like 1234.50, 1'234.50, or 1.234,50",
    "currency" => "is not a currency code like CHF"
  }

  @doc """
  Parses a CSV export into a validated `ParsedStatement.page()`, or returns a
  `csv_` failure code. `default_currency` stands in when the file has no
  currency column.
  """
  @spec parse(binary(), String.t()) :: {:ok, ParsedStatement.page()} | {:error, String.t()}
  def parse(csv, default_currency) when is_binary(csv) and is_binary(default_currency) do
    with {:ok, text} <- decode(csv),
         {:ok, header, rows} <- find_table(text),
         :ok <- require_balance(header),
         {:ok, lines} <- read_rows(rows, header),
         {:ok, currency} <- currency(lines, default_currency),
         {:ok, ordered, opening, closing} <- chain(lines, header_name(header, :balance)) do
      dates = Enum.map(ordered, & &1.booking_date)

      raw = %{
        "account_ref" => nil,
        "currency" => currency,
        "period_start" => iso(Enum.min(dates, Date, fn -> nil end)),
        "period_end" => iso(Enum.max(dates, Date, fn -> nil end)),
        "opening_balance_cents" => opening,
        "closing_balance_cents" => closing,
        "lines" => Enum.map(ordered, &page_line(&1, currency))
      }

      case ParsedStatement.parse_page(raw) do
        {:ok, page} -> {:ok, page}
        {:error, {:validation_failed, _errors}} -> {:error, "unreadable_file"}
      end
    end
  end

  @doc """
  Words a `csv_` failure code from `parse/2` as a short phrase for the user,
  or returns `nil` for any other code.
  """
  @spec describe(String.t()) :: String.t() | nil
  def describe("csv_missing_columns:" <> missing) do
    labels = missing |> String.split(",") |> Enum.map(&Map.fetch!(@labels, &1))
    "no #{join_or(labels)} column was found"
  end

  def describe("csv_invalid_cell:" <> detail) do
    case String.split(detail, ":", parts: 3) do
      [row, "empty", column] -> "row #{row} has no #{quoted(column)} value"
      [row, kind, column] -> "row #{row}: the #{quoted(column)} value #{Map.fetch!(@kinds, kind)}"
    end
  end

  def describe("csv_both_amounts:" <> row),
    do: "row #{row} has both a debit and a credit amount"

  def describe("csv_mixed_currencies:" <> rows) do
    [first, second] = String.split(rows, ",")

    "rows #{first} and #{second} are in different currencies; " <>
      "export one currency balance per file"
  end

  def describe("csv_balance_mismatch:" <> detail) do
    [row, column] = String.split(detail, ":", parts: 2)

    "row #{row}: the #{quoted(column)} value is not the balance before it " <>
      "plus this row's amount"
  end

  def describe("csv_no_balances:" <> column), do: "every #{quoted(column)} value is empty"
  def describe("csv_no_rows"), do: "the file has column names but no transactions"

  def describe("csv_not_text"),
    do: "the file is not a text CSV; export it as CSV rather than as a spreadsheet"

  def describe("csv_ambiguous_order"),
    do:
      "the rows share one date and their balances add up both top to bottom and " <>
        "bottom to top; export the time column too, or a longer period"

  def describe(_code), do: nil

  @doc false
  @spec failure_code_samples() :: [String.t()]
  def failure_code_samples do
    missing =
      [Enum.join(Map.keys(@labels), ",")] ++
        Enum.map(Map.keys(@labels), &"csv_missing_columns:#{&1}")

    invalid =
      ["csv_invalid_cell:5:empty:Betrag"] ++
        Enum.map(Map.keys(@kinds), &"csv_invalid_cell:5:#{&1}:Datum")

    ["csv_missing_columns:" <> hd(missing) | tl(missing)] ++
      invalid ++
      [
        "csv_both_amounts:5",
        "csv_mixed_currencies:2,3",
        "csv_balance_mismatch:9:Saldo",
        "csv_no_balances:Saldo",
        "csv_no_rows",
        "csv_not_text",
        "csv_ambiguous_order"
      ]
  end

  defp join_or([one]), do: one
  defp join_or([first, second]), do: "#{first} or #{second}"

  defp join_or(many),
    do: "#{many |> Enum.drop(-1) |> Enum.join(", ")}, or #{List.last(many)}"

  defp quoted(column), do: "“#{column}”"

  # UTF-8, UTF-16, or UTF-32 by byte order mark, else UTF-8 or Latin-1. A NUL
  # left after decoding means a spreadsheet or another binary file, which
  # Postgres could not store as text either.
  defp decode(binary) do
    {encoding, bom} = :unicode.bom_to_encoding(binary)
    body = binary_part(binary, bom, byte_size(binary) - bom)

    text =
      cond do
        encoding not in [:latin1, :utf8] -> :unicode.characters_to_binary(body, encoding)
        String.valid?(body) -> body
        true -> :unicode.characters_to_binary(body, :latin1)
      end

    if is_binary(text) and not String.contains?(text, <<0>>),
      do: {:ok, text},
      else: {:error, "csv_not_text"}
  end

  # Rows keep their 1-based number in the file, blank rows included.
  defp find_table(text) do
    tables =
      for separator <- [?,, ?;, ?\t] do
        text
        |> split_rows(separator)
        |> Enum.with_index(1)
        |> Enum.reject(fn {row, _number} -> blank_row?(row) end)
      end

    Enum.find_value(tables, &header_and_rows/1) || {:error, no_table_code(tables)}
  end

  defp header_and_rows([]), do: nil

  defp header_and_rows([{row, _number} | rest]) do
    header = %{columns: columns(row), names: row}

    if missing_columns(header.columns) == [],
      do: {:ok, header, rest},
      else: header_and_rows(rest)
  end

  defp no_table_code(tables) do
    tables
    |> Enum.flat_map(&Enum.take(&1, 20))
    |> Enum.map(fn {row, _number} -> columns(row) end)
    |> Enum.max_by(&map_size/1, fn -> %{} end)
    |> missing_columns()
    |> missing_code()
  end

  defp missing_columns(columns) do
    amount? =
      Map.has_key?(columns, :amount) or
        (Map.has_key?(columns, :debit) and Map.has_key?(columns, :credit))

    for {name, false} <- [
          {"date", Map.has_key?(columns, :date)},
          {"description", Map.has_key?(columns, :description)},
          {"amount", amount?}
        ],
        do: name
  end

  defp require_balance(%{columns: %{balance: _index}}), do: :ok
  defp require_balance(_header), do: {:error, missing_code(["balance"])}

  defp missing_code(missing), do: "csv_missing_columns:#{Enum.join(missing, ",")}"

  defp columns(header) do
    names = Enum.map(header, &column_name/1)

    for {column, synonyms} <- @columns,
        index = Enum.find_value(synonyms, &Enum.find_index(names, fn name -> name == &1 end)),
        into: %{},
        do: {column, index}
  end

  # "Betrag (CHF)" and "Gutschrift in CHF" name the same column as "Betrag"
  # and "Gutschrift"; only 3-letter ISO currency tags are stripped so
  # arbitrary parenthetical text cannot match a header synonym.
  defp column_name(cell) do
    cell
    |> :unicode.characters_to_nfd_binary()
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.replace(~r/\(\s*[A-Z]{3}\s*\)/, "")
    |> squish()
    |> String.replace(~r/ in [A-Z]{3}\z/, "")
    |> String.downcase()
  end

  defp read_rows(rows, header) do
    rows
    |> Enum.reject(fn {row, _number} -> summary_row?(row, header.columns) end)
    |> Enum.reduce_while({:ok, []}, fn {row, number}, {:ok, lines} ->
      case read_row(row, number, header) do
        {:ok, line} -> {:cont, {:ok, [line | lines]}}
        {:error, _code} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, []} -> {:error, "csv_no_rows"}
      {:ok, lines} -> {:ok, Enum.reverse(lines)}
      error -> error
    end
  end

  # A row without a date and without a description, such as "Total;;;1'234.50",
  # is a footer or a subtotal, not a line. A described row with a bad date
  # still fails, so no transaction is dropped silently.
  defp summary_row?(row, columns) do
    cell(row, columns, :description) == nil and date(cell(row, columns, :date)) == :error
  end

  defp read_row(row, number, header) do
    field = &field(row, number, header, &1, &2, &3)

    with {:ok, booking_date} <- field.(:date, "date", true),
         {:ok, value_date} <- field.(:value_date, "date", false),
         {:ok, amount} <- row_amount(row, number, header),
         {:ok, balance} <- field.(:balance, "number", false),
         {:ok, currency} <- field.(:currency, "currency", false),
         time = time(cell(row, header.columns, :time) || cell(row, header.columns, :date)),
         {:ok, original_amount} <- field.(:original_amount, "number", false),
         {:ok, original_currency} <- field.(:original_currency, "currency", false) do
      {:ok,
       %{
         number: number,
         booking_date: booking_date,
         time: time,
         value_date: value_date,
         description: cell(row, header.columns, :description) || "(no description)",
         amount_cents: amount,
         balance_cents: balance,
         currency: currency,
         original:
           original_amount && original_currency && {abs(original_amount), original_currency}
       }}
    end
  end

  defp field(row, number, header, column, kind, required?) do
    case cell(row, header.columns, column) do
      nil when required? -> invalid(number, "empty", header, column)
      nil -> {:ok, nil}
      value -> with :error <- parse_cell(kind, value), do: invalid(number, kind, header, column)
    end
  end

  defp parse_cell("date", value), do: date(value)
  defp parse_cell("number", value), do: cents(value)
  defp parse_cell("currency", value), do: currency_code(value)

  defp row_amount(row, number, %{columns: columns} = header) do
    raw_debit = cell(row, columns, :debit)
    raw_credit = cell(row, columns, :credit)
    debit = nonzero(raw_debit)
    credit = nonzero(raw_credit)

    case {cell(row, columns, :amount), debit, credit} do
      {amount, _debit, _credit} when is_binary(amount) ->
        with :error <- cents(amount), do: invalid(number, "number", header, :amount)

      {nil, debit, nil} when is_binary(debit) ->
        signed(debit, -1, number, header, :debit)

      {nil, nil, credit} when is_binary(credit) ->
        signed(credit, 1, number, header, :credit)

      {nil, nil, nil} when is_binary(raw_debit) or is_binary(raw_credit) ->
        {:ok, 0}

      {nil, nil, nil} ->
        column = if Map.has_key?(columns, :amount), do: :amount, else: :debit
        invalid(number, "empty", header, column)

      {nil, _debit, _credit} ->
        {:error, "csv_both_amounts:#{number}"}
    end
  end

  # Some banks print 0.00 in the unused one of a debit and a credit column.
  defp nonzero(value), do: if(cents(value || "") == {:ok, 0}, do: nil, else: value)

  defp signed(value, sign, number, header, column) do
    case cents(value) do
      {:ok, cents} -> {:ok, sign * abs(cents)}
      :error -> invalid(number, "number", header, column)
    end
  end

  defp invalid(number, kind, header, column),
    do: {:error, limit("csv_invalid_cell:#{number}:#{kind}:#{header_name(header, column)}")}

  defp header_name(%{columns: columns, names: names}, column),
    do: names |> Enum.at(columns[column]) |> squish()

  defp currency_code(value) do
    code = Currency.normalize(value)
    if code =~ ~r/\A[A-Z]{3}\z/, do: {:ok, code}, else: :error
  end

  defp currency(lines, default) do
    case lines |> Enum.reject(&is_nil(&1.currency)) |> Enum.uniq_by(& &1.currency) do
      [] -> {:ok, default}
      [line] -> {:ok, line.currency}
      [first, second | _] -> {:error, "csv_mixed_currencies:#{first.number},#{second.number}"}
    end
  end

  # Tries the file order first unless the dates run backwards. Rows without
  # a balance are carried by the amounts until the next printed balance. When
  # neither order chains, the row reported is the first break in the order
  # tried first, which is the file's chronological order.
  # When the first and last rows share a date and time, the file's order is
  # unknown. Balances then can chain both ways, as when a top-up and a spend
  # of the same amount fall on one day, so two different chains are refused
  # rather than one guessed.
  defp chain(lines, balance_name) do
    direction = direction(hd(lines), List.last(lines))

    orders =
      if direction == :descending,
        do: [Enum.reverse(lines), lines],
        else: [lines, Enum.reverse(lines)]

    results = Enum.map(orders, &{&1, balances(&1, balance_name)})
    chains = for {ordered, {:ok, opening, closing}} <- results, do: {ordered, opening, closing}

    case {direction, chains} do
      {_direction, []} ->
        results |> hd() |> elem(1)

      {:unknown, [{_, o, c}, {_, other_o, other_c}]} when {o, c} != {other_o, other_c} ->
        {:error, "csv_ambiguous_order"}

      {_direction, [{ordered, opening, closing} | _]} ->
        {:ok, ordered, opening, closing}
    end
  end

  # By date, then by time when both rows print one.
  defp direction(first, last) do
    case Date.compare(first.booking_date, last.booking_date) do
      :lt -> :ascending
      :gt -> :descending
      :eq -> time_direction(first.time, last.time)
    end
  end

  defp time_direction(a, b) when is_tuple(a) and is_tuple(b) and a < b, do: :ascending
  defp time_direction(a, b) when is_tuple(a) and is_tuple(b) and a > b, do: :descending
  defp time_direction(_a, _b), do: :unknown

  # The time of day after a date, as in "20-10-2026 18:02:11.123", as a
  # comparable tuple, or `nil`.
  defp time(nil), do: nil

  defp time(value) do
    case Regex.run(~r/(\d{1,2}):(\d{2})(?::(\d{2})(?:[.,](\d+))?)?/, value) do
      nil ->
        nil

      [_ | parts] ->
        [hour, minute, second, fraction] = parts ++ List.duplicate("", 4 - length(parts))
        {to_int(hour), to_int(minute), to_int(second), String.pad_trailing(fraction, 9, "0")}
    end
  end

  defp to_int(""), do: 0
  defp to_int(digits), do: String.to_integer(digits)

  defp balances(lines, name) do
    Enum.reduce_while(lines, {nil, 0}, fn line, {running, moved} ->
      running = running && running + line.amount_cents

      case {running, line.balance_cents} do
        {_running, nil} ->
          {:cont, {running, moved + line.amount_cents}}

        {nil, balance} ->
          {:cont, {balance, moved + line.amount_cents}}

        {balance, balance} ->
          {:cont, {balance, moved + line.amount_cents}}

        {_running, _other} ->
          {:halt, {:error, limit("csv_balance_mismatch:#{line.number}:#{name}")}}
      end
    end)
    |> case do
      {closing, moved} when is_integer(closing) -> {:ok, closing - moved, closing}
      {nil, _moved} -> {:error, limit("csv_no_balances:#{name}")}
      error -> error
    end
  end

  # A foreign amount is kept only in another currency than the statement's,
  # so a conversion into this balance or a same-currency row carries none.
  defp page_line(line, currency) do
    {original_cents, original_currency} =
      case line.original do
        {cents, foreign} when foreign != currency and cents > 0 -> {cents, foreign}
        _none -> {nil, nil}
      end

    %{
      "original_amount_cents" => original_cents,
      "original_currency" => original_currency,
      "booking_date" => iso(line.booking_date),
      "value_date" => iso(line.value_date),
      "description" => line.description,
      "amount_cents" => abs(line.amount_cents),
      "direction" => if(line.amount_cents < 0, do: "debit", else: "credit")
    }
  end

  defp cell(row, columns, column) do
    with index when is_integer(index) <- columns[column],
         value when is_binary(value) <- Enum.at(row, index) do
      case squish(value) do
        "" -> nil
        text -> text
      end
    end
  end

  defp date(nil), do: :error

  defp date(value) do
    token = value |> String.split(["T", " "], parts: 2) |> hd()

    parts =
      case Regex.run(~r/\A(\d{4})-(\d{1,2})-(\d{1,2})\z/, token) do
        [_, year, month, day] -> {year, month, day}
        nil -> day_first(token)
      end

    with {year, month, day} <- parts,
         {:ok, date} <- Date.new(to_year(year), String.to_integer(month), String.to_integer(day)) do
      {:ok, date}
    else
      _invalid -> :error
    end
  end

  defp day_first(token) do
    case Regex.run(~r/\A(\d{1,2})[.\-\/](\d{1,2})[.\-\/](\d{4}|\d{2})\z/, token) do
      [_, day, month, year] -> {year, month, day}
      nil -> nil
    end
  end

  defp to_year(<<_, _>> = year), do: 2000 + String.to_integer(year)
  defp to_year(year), do: String.to_integer(year)

  @number ~r/\A(?:(?<plain>\d+)|(?<head>\d{1,3})(?<groups>(?<sep>['’ \x{A0}\x{202F},.])\d{3}(?:\k<sep>\d{3})*))(?:(?<mark>[.,])(?<fraction>\d{1,2}))?\z/u

  # Below 10^15 cents, so sums of lines stay far inside a Postgres bigint.
  @max_cents 1_000_000_000_000_000

  # Accepts "1234.5", "1'234.50", "1 234,50", "1.234,50", "1,234.50", "+12",
  # and "12.00-". Thousands groups must be whole, and a lone "." group needs
  # a decimal part, since "1.234" may be 1.234 or 1234. Anything else, such
  # as "12,3456", "1e25", or "Inf", is not an amount.
  defp cents(value) do
    {negative?, digits} = sign(value)

    with %{} = parts <- Regex.named_captures(@number, digits),
         true <- parts["sep"] == "" or parts["sep"] != parts["mark"],
         true <- parts["sep"] != "." or parts["mark"] != "",
         whole = String.replace(parts["plain"] <> parts["head"] <> parts["groups"], ~r/\D/, ""),
         cents =
           String.to_integer(whole) * 100 +
             String.to_integer(String.pad_trailing(parts["fraction"], 2, "0")),
         true <- cents < @max_cents do
      {:ok, if(negative?, do: -cents, else: cents)}
    else
      _invalid -> :error
    end
  end

  defp sign(value) do
    trimmed = String.trim(value)

    cond do
      String.starts_with?(trimmed, "-") ->
        {true, trimmed |> String.trim_leading("-") |> String.trim()}

      String.ends_with?(trimmed, "-") ->
        {true, trimmed |> String.trim_trailing("-") |> String.trim()}

      true ->
        {false, trimmed |> String.trim_leading("+") |> String.trim()}
    end
  end

  # `failure_code` is a varchar(255) and Postgres counts code points, so a
  # long header list loses its tail by code points, after composing accents.
  defp limit(code) do
    points = code |> :unicode.characters_to_nfc_binary() |> String.codepoints()

    if length(points) > 255,
      do: Enum.join(Enum.take(points, 254)) <> "…",
      else: Enum.join(points)
  end

  defp iso(nil), do: nil
  defp iso(date), do: Date.to_iso8601(date)

  defp squish(value), do: value |> String.split() |> Enum.join(" ")

  defp blank_row?(row), do: Enum.all?(row, &(String.trim(&1) == ""))

  ## RFC 4180 rows: quoted fields may hold separators, line breaks, and "".

  defp split_rows(text, separator), do: scan(text, separator, [], [], [], false)

  defp scan(<<?", ?", rest::binary>>, sep, field, row, rows, true),
    do: scan(rest, sep, [?" | field], row, rows, true)

  defp scan(<<?", rest::binary>>, sep, field, row, rows, true),
    do: scan(rest, sep, field, row, rows, false)

  defp scan(<<?", rest::binary>>, sep, [], row, rows, false),
    do: scan(rest, sep, [], row, rows, true)

  defp scan(<<char, rest::binary>>, sep, field, row, rows, false) when char == sep,
    do: scan(rest, sep, [], [field_text(field) | row], rows, false)

  defp scan(<<?\r, ?\n, rest::binary>>, sep, field, row, rows, false),
    do: scan(rest, sep, [], [], [end_row(field, row) | rows], false)

  defp scan(<<char, rest::binary>>, sep, field, row, rows, false) when char in [?\n, ?\r],
    do: scan(rest, sep, [], [], [end_row(field, row) | rows], false)

  defp scan(<<char, rest::binary>>, sep, field, row, rows, quoted?),
    do: scan(rest, sep, [char | field], row, rows, quoted?)

  defp scan(<<>>, _sep, [], [], rows, _quoted?), do: Enum.reverse(rows)

  defp scan(<<>>, _sep, field, row, rows, _quoted?),
    do: Enum.reverse([end_row(field, row) | rows])

  defp end_row(field, row), do: Enum.reverse([field_text(field) | row])
  defp field_text(field), do: field |> Enum.reverse() |> :erlang.list_to_binary()
end
