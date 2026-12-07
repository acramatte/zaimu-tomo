defmodule ZaimuTomo.Statements.Camt053Test do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ZaimuTomo.Statements.{Camt053, ParsedStatement}

  defp document(statements, version \\ "camt.053.001.04") do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <c:Document xmlns:c="urn:iso:std:iso:20022:tech:xsd:#{version}">
      <c:BkToCstmrStmt>#{statements}</c:BkToCstmrStmt>
    </c:Document>
    """
    |> String.replace(~r/<(\/?)(?![\/?]|c:)/, "<\\1c:")
  end

  defp stmt(iban, balances, entries, period \\ "") do
    """
    <Stmt>#{period}
      <Acct><Id><IBAN>#{iban}</IBAN></Id><Ccy>CHF</Ccy></Acct>
      #{balances}#{entries}
    </Stmt>
    """
  end

  defp bal(code, amount, ind, date),
    do:
      ~s(<Bal><Tp><CdOrPrtry><Cd>#{code}</Cd></CdOrPrtry></Tp><Amt Ccy="CHF">#{amount}</Amt><CdtDbtInd>#{ind}</CdtDbtInd><Dt><Dt>#{date}</Dt></Dt></Bal>)

  defp entry(amount, ind, date, extra \\ "", status \\ "<Sts>BOOK</Sts>"),
    do:
      ~s(<Ntry><Amt Ccy="CHF">#{amount}</Amt><CdtDbtInd>#{ind}</CdtDbtInd>#{status}<BookgDt><Dt>#{date}</Dt></BookgDt>#{extra}</Ntry>)

  test "reads booked entries with the counterparty first and a foreign amount" do
    entries =
      entry("42.00", "DBIT", "2026-10-03", """
      <NtryDtls><TxDtls><RltdPties><Cdtr><Nm>SBB CFF FFS</Nm></Cdtr></RltdPties>
      <RmtInf><Ustrd>Ticket   Bern</Ustrd></RmtInf></TxDtls></NtryDtls>
      <AddtlNtryInf>Debit card</AddtlNtryInf>
      """) <>
        entry("100.00", "CRDT", "2026-10-10", """
        <NtryDtls><TxDtls><RltdPties><Dbtr><Nm>Jane Doe</Nm></Dbtr><Cdtr><Nm>Me</Nm></Cdtr></RltdPties></TxDtls></NtryDtls>
        """) <>
        entry("25.00", "DBIT", "2026-10-20", """
        <NtryDtls><TxDtls><AmtDtls><InstdAmt><Amt Ccy="EUR">27.00</Amt></InstdAmt></AmtDtls></TxDtls></NtryDtls>
        <AddtlNtryInf>Card purchase</AddtlNtryInf>
        """) <>
        entry("9.00", "DBIT", "2026-10-31", "", "<Sts><Cd>PDNG</Cd></Sts>")

    xml =
      document(
        stmt(
          "CH93 0076 2011 6238 5295 7",
          bal("OPBD", "100.00", "DBIT", "2026-09-30") <>
            bal("CLBD", "67.00", "DBIT", "2026-10-31"),
          entries,
          "<FrToDt><FrDtTm>2026-10-01T00:00:00</FrDtTm><ToDtTm>2026-10-31T23:59:59</ToDtTm></FrToDt>"
        )
      )

    assert {:ok, %ParsedStatement.Page{} = page} = Camt053.parse(xml)
    assert page.account_ref == "CH93 0076 2011 6238 5295 7"
    assert {page.period_start, page.period_end} == {~D[2026-10-01], ~D[2026-10-31]}
    assert {page.opening_balance_cents, page.closing_balance_cents} == {-10_000, -6_700}

    assert [
             %{description: "SBB CFF FFS · Ticket Bern · Debit card", direction: :debit},
             %{description: "Jane Doe", direction: :credit, amount_cents: 10_000},
             %{
               amount_cents: 2_500,
               original_amount_cents: 2_700,
               original_currency: "EUR"
             }
           ] = page.lines
  end

  test "merges daily statements of one account: first opening, last closing, whole span" do
    day = fn date, open, close, entries ->
      stmt(
        "CH9300762011623852957",
        bal("PRCD", open, "CRDT", date) <> bal("CLBD", close, "CRDT", date),
        entries
      )
    end

    xml =
      document(
        day.("2026-10-01", "10.00", "8.00", entry("2.00", "DBIT", "2026-10-01")) <>
          day.("2026-10-02", "8.00", "11.50", entry("3.50", "CRDT", "2026-10-02")),
        "camt.053.001.08"
      )

    assert {:ok, %ParsedStatement.Page{} = page} = Camt053.parse(xml)
    assert {page.opening_balance_cents, page.closing_balance_cents} == {1_000, 1_150}
    assert {page.period_start, page.period_end} == {~D[2026-10-01], ~D[2026-10-02]}
    assert length(page.lines) == 2
  end

  describe "a foreign amount from a currency exchange and the entry's text" do
    # Wise's layout: account amount only, the rate, and the amount in the text.
    defp exchanged(chf, rate, info, opts \\ []) do
      unit = Keyword.get(opts, :unit, "CHF")
      target = Keyword.get(opts, :target, "EUR")

      xml =
        document(
          stmt(
            "CH93",
            bal("OPBD", "0", "CRDT", "2026-11-01"),
            entry(chf, "DBIT", "2026-11-03", """
            <AmtDtls><TxAmt><Amt Ccy="CHF">#{chf}</Amt><CcyXchg><SrcCcy>CHF</SrcCcy>
            <TrgtCcy>#{target}</TrgtCcy><UnitCcy>#{unit}</UnitCcy><XchgRate>#{rate}</XchgRate>
            </CcyXchg></TxAmt></AmtDtls><AddtlNtryInf>#{info}</AddtlNtryInf>
            """)
          )
        )

      {:ok, %ParsedStatement.Page{lines: [line]}} = Camt053.parse(xml)
      {line.original_amount_cents, line.original_currency}
    end

    test "keeps the printed amount when the rate confirms it" do
      assert exchanged("25.00", "1.08000", "Card transaction of 27.00 EUR issued by Hotel") ==
               {2_700, "EUR"}

      # 9.26 × 1.07953 = 9.99645 rounds to 10.00, a cent above what was printed.
      assert exchanged("9.26", "1.07953", "Card transaction of 9.99 EUR issued by Shop") ==
               {999, "EUR"}

      # A rate per unit of the target currency divides.
      assert exchanged("25.00", "0.925926", "EUR 1'027,00 and EUR 27,00", unit: "EUR") ==
               {2_700, "EUR"}
    end

    test "keeps nothing when no printed amount fits the rate" do
      assert exchanged("25.00", "1.08000", "Card transaction of 29.00 EUR issued by Hotel") ==
               {nil, nil}

      # Only an amount in the exchange's target currency counts.
      assert exchanged("25.00", "1.08000", "Card transaction of 27.00 USD issued by Hotel") ==
               {nil, nil}

      assert exchanged("25.00", "1.08000", "Converted into CHF", target: "CHF") == {nil, nil}
    end

    test "finds the amount next to a date, card digits, or a reference" do
      for info <- [
            "03.11.2026 27.00 EUR",
            "Card 4242 27.00 EUR",
            "EUR 27.00, 03.11.2026",
            "Ref 2026 27.00 EUR"
          ] do
        assert exchanged("25.00", "1.08000", info) == {2_700, "EUR"}, info
      end
    end

    test "ignores a rate that is not a plain decimal, without raising" do
      for rate <- ["Inf", "NaN", "1e3", "0"] do
        assert exchanged("25.00", rate, "27.00 EUR") == {nil, nil}, rate
      end
    end
  end

  test "reads indented values, multiple NtryDtls, and an entry with no description element" do
    xml =
      document(
        stmt(
          "CH93",
          ~s(<Bal><Tp><CdOrPrtry><Cd>OPBD</Cd></CdOrPrtry></Tp><Amt Ccy="CHF">\n  10.00\n</Amt><CdtDbtInd>CRDT</CdtDbtInd><Dt><Dt>2026-11-01</Dt></Dt></Bal>),
          entry("\n  1.00\n", "DBIT", "2026-11-02", "<NtryRef>FEE-77</NtryRef>") <>
            entry("2.00", "DBIT", "2026-11-03", """
            <NtryDtls><TxDtls><RltdPties><Cdtr><Nm>Part A</Nm></Cdtr></RltdPties></TxDtls></NtryDtls>
            <NtryDtls><TxDtls><AddtlTxInf>Interest</AddtlTxInf></TxDtls></NtryDtls>
            """) <>
            entry("3.00", "DBIT", "2026-11-04"),
          "<FrToDt><FrDtTm>\n 2026-11-01T00:00:00\n</FrDtTm><ToDtTm>2026-11-30</ToDtTm></FrToDt>"
        )
      )

    assert {:ok, %ParsedStatement.Page{} = page} = Camt053.parse(xml)
    assert {page.period_start, page.opening_balance_cents} == {~D[2026-11-01], 1_000}

    assert Enum.map(page.lines, &{&1.amount_cents, &1.description}) ==
             [{100, "FEE-77"}, {200, "Part A · Interest"}, {300, "(no description)"}]
  end

  test "keeps the printed period when a line is booked outside it" do
    xml =
      document(
        stmt(
          "CH93",
          bal("OPBD", "0", "CRDT", "2026-10-31"),
          entry("1.00", "DBIT", "2026-12-01"),
          "<FrToDt><FrDtTm>2026-11-01</FrDtTm><ToDtTm>2026-11-30</ToDtTm></FrToDt>"
        )
      )

    assert {:ok, %ParsedStatement.Page{period_start: ~D[2026-11-01], period_end: ~D[2026-11-30]}} =
             Camt053.parse(xml)
  end

  test "reads whole-number amounts and balances" do
    xml =
      document(
        stmt(
          "CH93",
          bal("OPBD", "100", "CRDT", "2026-11-01") <> bal("CLBD", "58", "CRDT", "2026-11-30"),
          entry("42", "DBIT", "2026-11-02", "<AddtlNtryInf>x</AddtlNtryInf>")
        )
      )

    assert {:ok, %ParsedStatement.Page{} = page} = Camt053.parse(xml)
    assert {page.opening_balance_cents, page.closing_balance_cents} == {10_000, 5_800}
    assert [%{amount_cents: 4_200}] = page.lines
  end

  test "refuses entries whose amounts are not plain decimals, without raising" do
    for value <- ["1e25", "Inf", "-1.00", "1.234"] do
      xml =
        document(
          stmt("CH93", "", entry(value, "DBIT", "2026-11-02", "<AddtlNtryInf>x</AddtlNtryInf>"))
        )

      assert Camt053.parse(xml) == {:error, :unreadable_file},
             "expected #{inspect(value)} to fail page validation"
    end
  end

  test "a period ending at the next midnight ends the day before" do
    period = fn to ->
      "<FrToDt><FrDtTm>2026-11-01T00:00:00+01:00</FrDtTm><ToDtTm>#{to}</ToDtTm></FrToDt>"
    end

    read = fn to ->
      xml = document(stmt("CH93", bal("OPBD", "0", "CRDT", "2026-10-31"), "", period.(to)))
      {:ok, %ParsedStatement.Page{period_end: period_end}} = Camt053.parse(xml)
      period_end
    end

    # Wise's camt.053.001.10 November export.
    assert read.("2026-12-01T00:00:00+01:00") == ~D[2026-11-30]
    assert read.("2026-12-01T00:00:00Z") == ~D[2026-11-30]
    assert read.("2026-11-30T23:59:59.999+01:00") == ~D[2026-11-30]
    assert read.("2026-11-30") == ~D[2026-11-30]
  end

  test "refuses statements of two accounts in one file" do
    xml =
      document(
        stmt("CH9300762011623852957", bal("OPBD", "0", "CRDT", "2026-10-01"), "") <>
          stmt("CH5604835012345678009", bal("OPBD", "0", "CRDT", "2026-10-01"), "")
      )

    assert Camt053.parse(xml) == {:error, :inconsistent_header}
  end

  test "refuses entity declarations and files that are not camt.053" do
    assert Camt053.parse(~s(<?xml version="1.0"?><!DOCTYPE x [<!ENTITY a "b">]><x>&a;</x>)) ==
             {:error, :unreadable_file}

    assert Camt053.parse("<Document><Other/></Document>") == {:error, :unreadable_file}
    assert Camt053.parse("Date,Amount") == {:error, :unreadable_file}
  end

  property "parse/1 never raises on arbitrary binaries or corrupted XML fragments" do
    check all(
            raw <-
              StreamData.one_of([
                StreamData.binary(max_length: 120),
                StreamData.string(:printable, max_length: 120),
                StreamData.map(StreamData.string(:alphanumeric, max_length: 20), fn text ->
                  document(stmt("CH93", "", "<Ntry><Amt>#{text}</Amt><Sts>BOOK</Sts></Ntry>"))
                end)
              ])
          ) do
      case Camt053.parse(raw) do
        {:ok, %ParsedStatement.Page{}} -> :ok
        {:error, failure} -> assert failure in Camt053.failures()
      end
    end
  end
end
