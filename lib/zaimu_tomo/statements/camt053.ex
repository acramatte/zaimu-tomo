defmodule ZaimuTomo.Statements.Camt053 do
  @moduledoc """
  Reads an ISO 20022 CAMT.053 bank-to-customer statement into the page map
  that `ZaimuTomo.Statements.ParsedStatement.parse_page/1` takes, so a bank's
  structured export skips OCR and the extractor. Pure: no database, no HTTP.

  Elements are matched by local name, so every camt.053 version and namespace
  prefix reads the same. The parser refuses entity declarations and never
  fetches external entities.

  A file may hold several `Stmt` elements of one account, such as one per day.
  They merge into one statement in file order: the opening balance (`OPBD`,
  else `PRCD`) of the first, the closing balance (`CLBD`) of the last, and the
  period from the earliest to the latest statement date. Line dates stand in
  only when no statement prints a period or a balance date, so a line booked
  outside the printed period still meets `ParsedStatement`'s date check. Statements of different
  accounts or currencies fail with `:inconsistent_header`. Only booked entries
  become lines; pending (`PDNG`) and informational (`INFO`) ones are skipped.

  A line's foreign amount is its transaction's instructed amount in another
  currency or, when the bank gives only the account amount and a currency
  exchange, the amount in the target currency printed in the entry's text that
  the exchange rate confirms (see `exchanged/4`).
  """

  @type failure :: :unreadable_file | :inconsistent_header

  @doc "Parses a camt.053 document into a page map with string keys."
  @spec parse(binary()) :: {:ok, map()} | {:error, failure()}
  def parse(xml) when is_binary(xml) do
    with {:ok, root} <- parse_xml(xml),
         [_ | _] = statements <- root |> child("BkToCstmrStmt") |> children("Stmt"),
         {:ok, header} <- merge(Enum.map(statements, &statement/1)) do
      {:ok, header}
    else
      {:error, _failure} = error -> error
      _not_camt -> {:error, :unreadable_file}
    end
  end

  # Without a period or an account currency, the balances' dates and
  # currency stand in for them.
  defp statement(stmt) do
    account = child(stmt, "Acct")
    balances = children(stmt, "Bal")
    opening = balance(balances, ["OPBD", "PRCD"])
    closing = balance(balances, ["CLBD"])
    period = child(stmt, "FrToDt")

    %{
      account_ref: text(account, ["Id", "IBAN"]) || text(account, ["Id", "Othr", "Id"]),
      currency: text(account, ["Ccy"]) || opening.currency,
      period_start: date(child(period, "FrDtTm")) || opening.date,
      period_end: period_end(child(period, "FrDtTm"), child(period, "ToDtTm")) || closing.date,
      opening: opening.cents,
      closing: closing.cents,
      lines: stmt |> children("Ntry") |> Enum.filter(&booked?/1) |> Enum.map(&line/1)
    }
  end

  defp merge(statements) do
    refs = statements |> Enum.map(&compact(&1.account_ref)) |> Enum.reject(&is_nil/1)
    currencies = statements |> Enum.map(& &1.currency) |> Enum.reject(&is_nil/1)

    if length(Enum.uniq(refs)) <= 1 and length(Enum.uniq(currencies)) <= 1 do
      lines = Enum.flat_map(statements, & &1.lines)
      dates = Enum.map(lines, & &1["booking_date"])
      starts = Enum.map(statements, & &1.period_start)
      ends = Enum.map(statements, & &1.period_end)

      {:ok,
       %{
         "account_ref" => Enum.find_value(statements, & &1.account_ref),
         "currency" => List.first(currencies),
         "period_start" => iso(extreme(starts, :min) || extreme(dates, :min)),
         "period_end" => iso(extreme(ends, :max) || extreme(dates, :max)),
         "opening_balance_cents" => List.first(statements).opening,
         "closing_balance_cents" => List.last(statements).closing,
         "lines" => Enum.map(lines, &iso_dates/1)
       }}
    else
      {:error, :inconsistent_header}
    end
  end

  defp compact(nil), do: nil
  defp compact(ref), do: String.replace(ref, ~r/\s+/, "")

  # The first balance of the first code present, or an empty one.
  defp balance(balances, codes) do
    found =
      Enum.find_value(codes, fn code ->
        Enum.find(balances, &(text(&1, ["Tp", "CdOrPrtry", "Cd"]) == code))
      end)

    {cents, currency} = amount(found)
    %{cents: signed(cents, found), currency: currency, date: date(child(found, "Dt"))}
  end

  # camt.053.001.02 to .07 hold the status as text, later versions in `Sts/Cd`.
  defp booked?(entry), do: (text(entry, ["Sts"]) || text(entry, ["Sts", "Cd"])) == "BOOK"

  defp line(entry) do
    {cents, _currency} = amount(entry)
    debit? = text(entry, ["CdtDbtInd"]) == "DBIT"
    details = entry |> children("NtryDtls") |> Enum.flat_map(&children(&1, "TxDtls"))
    {original_cents, original_currency} = original(entry, details)

    %{
      "booking_date" => date(child(entry, "BookgDt")) || date(child(entry, "ValDt")),
      "value_date" => date(child(entry, "ValDt")),
      "description" => description(entry, details, debit?),
      "amount_cents" => cents,
      "direction" => if(debit?, do: "debit", else: "credit"),
      "original_amount_cents" => original_cents,
      "original_currency" => original_currency
    }
  end

  # The counterparty is the creditor of a payment out and the debtor of a
  # payment in. Its name comes first so the matcher finds an issuer in it.
  defp description(entry, details, debit?) do
    party = if debit?, do: "Cdtr", else: "Dbtr"

    from_details =
      Enum.flat_map(details, fn tx ->
        parties = child(tx, "RltdPties")

        [
          text(parties, [party, "Nm"]) || text(parties, [party, "Pty", "Nm"]),
          tx |> child("RmtInf") |> children("Ustrd") |> Enum.map_join(" ", &content/1),
          text(tx, ["AddtlTxInf"])
        ]
      end)

    (from_details ++ [text(entry, ["AddtlNtryInf"])])
    |> Enum.map(&squish/1)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.uniq()
    |> Enum.join(" · ")
    |> case do
      "" -> text(entry, ["NtryRef"]) || "(no description)"
      description -> description
    end
  end

  # A foreign amount comes from a single transaction's instructed amount in
  # another currency, else from an exchange that the entry's text confirms.
  defp original(entry, details) when length(details) <= 1 do
    {cents, currency} = amount(entry)
    tx = List.first(details)

    instructed(tx, currency) || exchanged(entry, tx, cents, currency) || {nil, nil}
  end

  defp original(_entry, _details), do: {nil, nil}

  defp instructed(tx, currency) do
    case tx |> child("AmtDtls") |> child("InstdAmt") |> amount() do
      {cents, foreign} when foreign not in [nil, currency] and is_integer(cents) ->
        {cents, foreign}

      _same ->
        nil
    end
  end

  # Some banks, Wise among them, give a card payment abroad only in the
  # account currency, with a `CcyXchg` naming the target currency and the
  # rate, and print the exact foreign amount in the entry's text ("Card
  # transaction of 9.99 USD"). The amount times the rate is off by a cent
  # often enough that the matcher, which needs exact amounts, cannot use it,
  # so a printed amount in the target currency is kept only when it is
  # within the rounding of that product. No printed amount fits: no foreign
  # amount, rather than a guess.
  defp exchanged(entry, tx, cents, currency) do
    with {_name, _attrs, _kids} = xchg <- currency_exchange(entry, tx),
         true <- text(xchg, ["SrcCcy"]) in [nil, currency],
         foreign when is_binary(foreign) <- text(xchg, ["TrgtCcy"]),
         true <- foreign != currency and foreign =~ ~r/\A[A-Z]{3}\z/,
         {:ok, expected, tolerance} <- converted(cents, xchg, foreign) do
      entry
      |> texts(tx)
      |> Enum.flat_map(&printed_amounts(&1, foreign))
      |> Enum.find(&(abs(&1 - expected) <= tolerance))
      |> then(&(&1 && {&1, foreign}))
    else
      _no_exchange -> nil
    end
  end

  defp currency_exchange(entry, tx) do
    for node <- [entry, tx],
        kind <- ["TxAmt", "InstdAmt", "CntrValAmt", "AnncdPstngAmt"],
        xchg = node |> child("AmtDtls") |> child(kind) |> child("CcyXchg"),
        reduce: nil,
        do: (found -> found || xchg)
  end

  # `UnitCcy` is the currency one unit of which the rate prices: the source
  # (or none, as Wise and most banks write it) multiplies, the target divides.
  # The tolerance covers the cent the account amount was rounded to, the
  # rate's last printed digit, and the cent the foreign amount was rounded to.
  defp converted(cents, xchg, foreign) when is_integer(cents) do
    with value when is_binary(value) <- text(xchg, ["XchgRate"]),
         true <- value =~ ~r/\A\d{1,12}(\.\d{1,12})?\z/,
         {rate, ""} <- Decimal.parse(value),
         true <- Decimal.gt?(rate, 0) do
      factor = if text(xchg, ["UnitCcy"]) == foreign, do: Decimal.div(1, rate), else: rate
      half_digit = Decimal.div(Decimal.new(1, 5, rate.exp - 1), rate)

      tolerance =
        factor
        |> Decimal.mult(Decimal.add(Decimal.new("0.5"), Decimal.mult(cents, half_digit)))
        |> Decimal.add(1)
        |> Decimal.round(0, :ceiling)

      expected = cents |> Decimal.mult(factor) |> Decimal.round(0, :half_up)
      {:ok, Decimal.to_integer(expected), Decimal.to_integer(tolerance)}
    else
      _invalid -> :error
    end
  end

  defp converted(_cents, _xchg, _foreign), do: :error

  defp texts(entry, tx) do
    remittance = tx |> child("RmtInf") |> children("Ustrd")
    [child(entry, "AddtlNtryInf"), child(tx, "AddtlTxInf") | remittance] |> Enum.map(&content/1)
  end

  # Amounts written next to the currency code, before or after it.
  defp printed_amounts(nil, _currency), do: []

  # A number is whole thousands groups or plain digits, with an optional
  # one- or two-digit decimal part, and starts and ends at a number boundary,
  # so a date, card digits, or a reference next to it is never swallowed.
  defp printed_amounts(text, currency) do
    number =
      "(?<![\\d.,'’])(\\d{1,3}(?:['’ ,.]\\d{3})+(?:[.,]\\d{1,2})?|\\d+(?:[.,]\\d{1,2})?)(?![\\d]|[.,]\\d)"

    ~r/#{number}\s?#{currency}\b|\b#{currency}\s?#{number}/u
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.flat_map(fn groups -> groups |> Enum.reject(&(&1 == "")) |> Enum.take(1) end)
    |> Enum.flat_map(&printed_cents/1)
  end

  # The matched number's last "." or "," before one or two final digits is
  # its decimal mark; every other separator groups thousands.
  defp printed_cents(number) do
    {whole, fraction} =
      case Regex.run(~r/\A(.*)[.,](\d{1,2})\z/, number) do
        [_, whole, fraction] -> {whole, fraction}
        nil -> {number, ""}
      end

    case cents(String.replace(whole, ~r/\D/, "") <> "." <> fraction) do
      nil -> []
      value -> [value]
    end
  end

  defp amount(nil), do: {nil, nil}

  defp amount(node) do
    case child(node, "Amt") do
      {_name, attrs, _children} = amt ->
        {amt |> content() |> String.trim() |> cents(), attrs["Ccy"]}

      nil ->
        {nil, nil}
    end
  end

  defp signed(nil, _node), do: nil
  defp signed(cents, node), do: if(text(node, ["CdtDbtInd"]) == "DBIT", do: -cents, else: cents)

  defp cents(nil), do: nil

  # Below 10^15 cents, so sums of lines stay far inside a Postgres bigint.
  @max_cents 1_000_000_000_000_000

  # An ISO 20022 amount is a plain decimal; "1e25" or "Inf" is not one.
  defp cents(value) do
    # `Regex.run/2` leaves out an unmatched trailing group, so a whole
    # number such as "100" has no fraction element.
    with [_, whole | fraction] <- Regex.run(~r/\A(\d{1,13})(?:\.(\d{0,2})0*)?\z/, value),
         fraction = String.pad_trailing(List.first(fraction, ""), 2, "0"),
         cents = String.to_integer(whole) * 100 + String.to_integer(fraction),
         true <- cents < @max_cents do
      cents
    else
      _invalid -> nil
    end
  end

  # Some banks, Wise among them, end a period at the next day's midnight
  # (`2026-12-01T00:00:00` for November), which excludes that day. A period
  # that ends at midnight after it starts therefore ends the day before.
  defp period_end(from, to) do
    with %Date{} = last <- date(to) do
      midnight? = String.trim(content(to)) =~ ~r/T00:00(:00(\.0+)?)?(Z|[+-]\d{2}:?\d{2})?\s*\z/
      first = date(from)

      if (midnight? and first) && Date.after?(last, first),
        do: Date.add(last, -1),
        else: last
    end
  end

  # `Dt` or `DtTm` under a date choice, or the text of a `FrDtTm`/`ToDtTm`.
  defp date(nil), do: nil

  defp date(node) do
    value = text(node, ["Dt"]) || text(node, ["DtTm"]) || String.trim(content(node))

    case value && Date.from_iso8601(String.slice(value, 0, 10)) do
      {:ok, date} -> date
      _invalid -> nil
    end
  end

  defp iso(nil), do: nil
  defp iso(date), do: Date.to_iso8601(date)

  defp iso_dates(line),
    do: %{
      line
      | "booking_date" => iso(line["booking_date"]),
        "value_date" => iso(line["value_date"])
    }

  defp extreme(dates, :min), do: dates |> Enum.reject(&is_nil/1) |> Enum.min(Date, fn -> nil end)
  defp extreme(dates, :max), do: dates |> Enum.reject(&is_nil/1) |> Enum.max(Date, fn -> nil end)

  defp squish(nil), do: nil
  defp squish(value), do: value |> String.split() |> Enum.join(" ")

  ## A minimal element tree: `{local_name, %{attribute => value}, children}`,
  ## where children are elements and text binaries.

  defp child(nil, _name), do: nil
  defp child({_name, _attrs, children}, name), do: Enum.find(children, &match?({^name, _, _}, &1))

  defp children(nil, _name), do: []

  defp children({_name, _attrs, children}, name),
    do: Enum.filter(children, &match?({^name, _, _}, &1))

  defp text(node, path) do
    case Enum.reduce(path, node, &child(&2, &1)) do
      nil -> nil
      found -> found |> content() |> String.trim() |> then(&if(&1 == "", do: nil, else: &1))
    end
  end

  defp content(nil), do: nil

  defp content({_name, _attrs, children}),
    do: children |> Enum.filter(&is_binary/1) |> Enum.join()

  defp parse_xml(xml) do
    options = [
      :disallow_entities,
      {:external_entities, :none},
      {:event_state, [{nil, %{}, []}]},
      {:event_fun, &event/3}
    ]

    case :xmerl_sax_parser.stream(xml, options) do
      {:ok, [{nil, _attrs, [root]}], _rest} -> {:ok, normalize(root)}
      _error -> {:error, :unreadable_file}
    end
  catch
    _kind, _reason -> {:error, :unreadable_file}
  end

  defp event({:startElement, _uri, name, _qname, attributes}, _location, stack) do
    attrs =
      Map.new(attributes, fn {_uri, _prefix, key, value} -> {to_string(key), to_string(value)} end)

    [{to_string(name), attrs, []} | stack]
  end

  defp event({:endElement, _uri, _name, _qname}, _location, [element, {name, attrs, kids} | rest]),
       do: [{name, attrs, [element | kids]} | rest]

  defp event({:characters, chars}, _location, [{name, attrs, kids} | rest]),
    do: [{name, attrs, [List.to_string(chars) | kids]} | rest]

  defp event(_event, _location, stack), do: stack

  defp normalize({name, attrs, kids}),
    do: {name, attrs, kids |> Enum.reverse() |> Enum.map(&normalize_child/1)}

  defp normalize_child(text) when is_binary(text), do: text
  defp normalize_child(element), do: normalize(element)
end
