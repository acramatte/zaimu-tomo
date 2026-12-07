defmodule ZaimuTomo.Statements.CsvStatement do
  @moduledoc """
  Reads a bank's CSV export into the page map that
  `ZaimuTomo.Statements.ParsedStatement.parse_page/1` takes, so it skips OCR
  and the extractor. Pure: no database, no HTTP.

  Columns are found by their header, in English, German, or French, so their
  order and any extra columns do not matter. The header is the first row that
  names a date, a description, and either an amount or a debit and a credit
  column; rows above it are skipped. The delimiter is a comma, a semicolon, or
  a tab, and a file that is not UTF-8 is read as Latin-1.

  A CSV prints no opening or closing balance, so both come from the balance
  column, which is required: each balance printed must equal the one before
  plus the amounts in between, either top to bottom or, for newest-first
  exports, bottom to top. The period runs from the first to the last booking
  date.

  A refusal is a `csv_` failure code that `describe_failure/1` words for the
  user. It names the file row (counting every row, as a spreadsheet does),
  the column as its header prints it, and, when a column is missing, the
  headers the file has. It never holds a cell's value, so no amount or
  counterparty is stored, and it fits the 255-character `failure_code`.

  A row keeps an original amount when the file has an original amount and an
  original currency column (Wise names them `Exchange To Amount` and
  `Exchange To`) and that currency is not the statement's.

  Dates are ISO (`2026-10-03`) or day first (`03.10.2026`, `03-10-2026`,
  `03/10/2026`); anything after the date, such as a time, is ignored.
  """

  alias ZaimuTomo.Currency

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
  Parses a CSV export into a page map with string keys, or returns a `csv_`
  failure code. `default_currency` is the statement currency when the file
  has no currency column.
  """
  @spec parse(binary(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def parse(csv, default_currency) when is_binary(csv) and is_binary(default_currency) do
    with {:ok, text} <- decode(csv),
         {:ok, header, rows} <- find_table(text),
         :ok <- require_balance(header),
         {:ok, lines} <- read_rows(rows, header),
         {:ok, currency} <- currency(lines, default_currency),
         {:ok, ordered, opening, closing} <- chain(lines, header_name(header, :balance)) do
      dates = Enum.map(ordered, & &1.booking_date)

      {:ok,
       %{
         "account_ref" => nil,
         "currency" => currency,
         "period_start" => iso(Enum.min(dates, Date, fn -> nil end)),
         "period_end" => iso(Enum.max(dates, Date, fn -> nil end)),
         "opening_balance_cents" => opening,
         "closing_balance_cents" => closing,
         "lines" => Enum.map(ordered, &page_line(&1, currency))
       }}
    end
  end

  @doc """
  Words a `csv_` failure code from `parse/2` as a short phrase for the user,
  or returns `nil` for any other code.
  """
  @spec describe(String.t()) :: String.t() | nil
  def describe("csv_missing_columns:" <> detail) do
    [missing, found] = String.split(detail, ":", parts: 2)
    labels = missing |> String.split(",") |> Enum.map(&Map.get(@labels, &1, &1))
    wanted = "no #{Enum.join(labels, " or ")} column was found"

    if found == "",
      do: "#{wanted}, and no row of the file names a known column",
      else: "#{wanted}; the file's columns are: #{found}"
  end

  def describe("csv_invalid_cell:" <> detail) do
    case String.split(detail, ":", parts: 3) do
      [row, "empty", column] -> "row #{row} has no #{quoted(column)} value"
      [row, kind, column] -> "row #{row}: the #{quoted(column)} value #{Map.get(@kinds, kind)}"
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

  # Reports the row with the most known columns among the first rows,
  # splitting by the delimiter whose best row knows the most columns.
  defp no_table_code(tables) do
    row =
      tables
      |> Enum.map(fn table ->
        table
        |> Enum.take(20)
        |> Enum.map(fn {row, _number} -> row end)
        |> Enum.max_by(&map_size(columns(&1)), fn -> [] end)
      end)
      |> Enum.max_by(&map_size(columns(&1)), fn -> [] end)

    row |> columns() |> missing_columns() |> missing_code(row)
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
  defp require_balance(%{names: names}), do: {:error, missing_code(["balance"], names)}

  # Only a row that names at least one known column is a header row, and
  # only its cells that read like a column name are listed: short and
  # without digits, so no amount, date, IBAN, or reference is stored. A
  # preamble or data row lists nothing.
  defp missing_code(missing, row) do
    found =
      if map_size(columns(row)) == 0,
        do: "",
        else: row |> Enum.map(&squish/1) |> Enum.filter(&column_like?/1) |> Enum.join(", ")

    limit("csv_missing_columns:#{Enum.join(missing, ",")}:#{found}")
  end

  defp column_like?(cell), do: cell != "" and String.length(cell) <= 40 and not (cell =~ ~r/\d/)

  defp columns(header) do
    names = Enum.map(header, &column_name/1)

    for {column, synonyms} <- @columns,
        index = Enum.find_value(synonyms, &Enum.find_index(names, fn name -> name == &1 end)),
        into: %{},
        do: {column, index}
  end

  # "Betrag (CHF)" and "Gutschrift in CHF" name the same column as "Betrag"
  # and "Gutschrift"; accents are dropped so "Débit" is "debit".
  defp column_name(cell) do
    cell
    |> :unicode.characters_to_nfd_binary()
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.downcase()
    |> String.replace(~r/\(.*?\)/, "")
    |> squish()
    |> String.replace(~r/ in [a-z]{3}\z/, "")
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
    debit = nonzero(cell(row, columns, :debit))
    credit = nonzero(cell(row, columns, :credit))

    case {cell(row, columns, :amount), debit, credit} do
      {amount, _debit, _credit} when is_binary(amount) ->
        with :error <- cents(amount), do: invalid(number, "number", header, :amount)

      {nil, debit, nil} when is_binary(debit) ->
        signed(debit, -1, number, header, :debit)

      {nil, nil, credit} when is_binary(credit) ->
        signed(credit, 1, number, header, :credit)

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
