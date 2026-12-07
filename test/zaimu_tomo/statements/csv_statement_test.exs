defmodule ZaimuTomo.Statements.CsvStatementTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ZaimuTomo.Statements
  alias ZaimuTomo.Statements.{CsvStatement, ParsedStatement}

  # Wise's balance export: newest first, signed amounts, day-first dates.
  @wise """
  "TransferWise ID",Date,"Date Time",Amount,Currency,Description,"Payment Reference","Running Balance","Exchange From","Exchange To",Merchant,"Total fees","Exchange To Amount"
  CARD-3,20-10-2026,"20-10-2026 18:02:11.123",-25.00,CHF,"Card transaction of 27.00 EUR issued by Hotel Roma",,67.00,CHF,EUR,"Hotel Roma",0.00,27.00
  CONVERSION-2,10-10-2026,"10-10-2026 09:00:00.000",100.00,CHF,"Received money, with a comma",topup,92.00,EUR,CHF,,0.00,100.00
  CARD-1,03-10-2026,"03-10-2026 12:00:00.000",-42.00,CHF,"Card transaction of 42.00 CHF issued by SBB",,-8.00,,,SBB,0.00,
  """

  defp lines(%ParsedStatement.Page{lines: lines}),
    do: Enum.map(lines, &{&1.booking_date, &1.direction, &1.amount_cents})

  test "reads a newest-first export oldest first, with balances from the balance column" do
    assert {:ok, %ParsedStatement.Page{} = page} = CsvStatement.parse(@wise, "EUR")

    assert page.currency == "CHF"
    assert {page.period_start, page.period_end} == {~D[2026-10-03], ~D[2026-10-20]}
    # The balance before the oldest line, not the first printed one.
    assert {page.opening_balance_cents, page.closing_balance_cents} == {3_400, 6_700}

    assert lines(page) == [
             {~D[2026-10-03], :debit, 4_200},
             {~D[2026-10-10], :credit, 10_000},
             {~D[2026-10-20], :debit, 2_500}
           ]

    assert Enum.at(page.lines, 1).description == "Received money, with a comma"
  end

  test "keeps the foreign amount of a row spent in another currency, unsigned" do
    assert {:ok, %ParsedStatement.Page{} = page} = CsvStatement.parse(@wise, "CHF")

    # A conversion into this balance ends in its own currency, so it has none.
    assert Enum.map(page.lines, &{&1.original_amount_cents, &1.original_currency}) ==
             [{nil, nil}, {nil, nil}, {2_700, "EUR"}]
  end

  test "reads foreign amounts under other banks' column names" do
    csv = """
    Buchungsdatum;Buchungstext;Betrag;Saldo;Originalbetrag;Originalwährung
    03.10.2026;Hotel Roma;-25.00;75.00;-27.00;eur
    """

    assert {:ok, %ParsedStatement.Page{lines: [line]}} = CsvStatement.parse(csv, "CHF")
    assert {line.original_amount_cents, line.original_currency} == {2_700, "EUR"}
  end

  test "reads a Latin-1 semicolon export with debit and credit columns and a footer" do
    csv =
      :unicode.characters_to_binary(
        """
        Kontoauszug;;;;;
        Buchungsdatum;Valuta;Buchungstext;Belastung (CHF);Gutschrift (CHF);Saldo (CHF)
        01.10.2026;02.10.2026;Migros Zürich;1'234.50;;8'765.50
        05.10.2026;06.10.2026;Lohn Firma AG;;5'000.00;13'765.50
        Total;;;1'234.50;5'000.00;
        """,
        :unicode,
        :latin1
      )

    assert {:ok, %ParsedStatement.Page{} = page} = CsvStatement.parse(csv, "CHF")

    assert {page.opening_balance_cents, page.closing_balance_cents} ==
             {1_000_000, 1_376_550}

    assert lines(page) == [{~D[2026-10-01], :debit, 123_450}, {~D[2026-10-05], :credit, 500_000}]
    assert [%{description: "Migros Zürich", value_date: ~D[2026-10-02]} | _] = page.lines
  end

  test "reads European decimal commas and trailing minus signs" do
    csv = """
    Datum;Text;Betrag;Saldo
    01.10.2026;Kaffee;1.234,50-;-1.234,50
    02.10.2026;Refund;0,50;-1.234,00
    """

    assert {:ok, %ParsedStatement.Page{} = page} = CsvStatement.parse(csv, "EUR")
    assert lines(page) == [{~D[2026-10-01], :debit, 123_450}, {~D[2026-10-02], :credit, 50}]
    assert {page.opening_balance_cents, page.closing_balance_cents} == {0, -123_400}
  end

  describe "same-day rows" do
    # Truth: opening 100.00, top-up +50.00 at 10:00, spend -50.00 at 10:05.
    # Newest first, both orders chain: 100 + 50 = 150 reads as well as
    # 150 - 50 = 100, so only the time tells which balances are right.
    @same_day """
    Date,Date Time,Description,Amount,Running Balance
    03-10-2026,03-10-2026 10:05:00.000,Spend,-50.00,100.00
    03-10-2026,03-10-2026 10:00:00.000,Top-up,50.00,150.00
    """

    test "are ordered by their time column" do
      assert {:ok, %ParsedStatement.Page{} = page} = CsvStatement.parse(@same_day, "CHF")
      assert {page.opening_balance_cents, page.closing_balance_cents} == {10_000, 10_000}
      assert Enum.map(page.lines, & &1.description) == ["Top-up", "Spend"]
    end

    test "without a time are refused when both orders chain to different balances" do
      csv = String.replace(@same_day, ~r/,03-10-2026 10:0\d:00.000/, ",")

      assert {:error, "csv_ambiguous_order" = code} = CsvStatement.parse(csv, "CHF")
      assert CsvStatement.describe(code) =~ "export the time column too"
    end
  end

  describe "amounts" do
    defp amount(cell) do
      csv = "Date;Description;Amount;Balance\n2026-10-03;A;#{cell};0\n"

      case CsvStatement.parse(csv, "CHF") do
        {:ok, %ParsedStatement.Page{lines: [line]}} ->
          if line.direction == :debit, do: -line.amount_cents, else: line.amount_cents

        {:error, "csv_invalid_cell:2:number:Amount"} ->
          :invalid
      end
    end

    test "read whole thousands groups with either decimal mark" do
      assert amount("1'234.50") == 123_450
      assert amount("1 234,50") == 123_450
      assert amount("1\u00A0234,50") == 123_450
      assert amount("1.234,50") == 123_450
      assert amount("1,234.50") == 123_450
      assert amount("1,234") == 123_400
      assert amount("1234.5") == 123_450
      assert amount("12.00-") == -1_200
      assert amount("+12") == 1_200
    end

    test "refuse malformed or ambiguous numbers instead of rescaling them" do
      for cell <- [
            "12,3456",
            "1,2,3",
            "1.234",
            "12.345",
            "1'23.00",
            "1.234.567",
            "1e25",
            "Inf",
            "NaN"
          ] do
        assert amount(cell) == :invalid, "expected #{inspect(cell)} to be refused"
      end
    end

    test "ignore 0.00 in the unused one of a debit and a credit column and drop zero rows" do
      csv = """
      Datum;Text;Belastung;Gutschrift;Saldo
      03.10.2026;SBB;42.00;0.00;58.00
      03.10.2026;Card check;0.00;0.00;58.00
      03.10.2026;Info;0.00;;58.00
      04.10.2026;Lohn;0,00;100,00;158.00
      """

      assert {:ok, %ParsedStatement.Page{} = page} = CsvStatement.parse(csv, "CHF")
      assert {page.opening_balance_cents, page.closing_balance_cents} == {10_000, 15_800}

      assert lines(page) == [
               {~D[2026-10-03], :debit, 4_200},
               {~D[2026-10-04], :credit, 10_000}
             ]
    end
  end

  describe "refusals" do
    test "a balance that breaks the chain names its row, counted from the file's top" do
      csv = String.replace(@wise, "92.00", "93.00")

      assert {:error, code} = CsvStatement.parse(csv, "CHF")
      # Rows 4, 3, 2 oldest first: row 3 should read 92.00.
      assert code == "csv_balance_mismatch:3:Running Balance"

      assert CsvStatement.describe(code) ==
               "row 3: the “Running Balance” value is not the balance before it plus this row's amount"

      refute CsvStatement.describe(code) =~ "93"
    end

    test "a bad cell names its row and header, after preamble and blank rows" do
      csv =
        "Kontoauszug\n\nDatum;Text;Betrag (CHF);Saldo\n01.10.2026;Kaffee;-4.50;10.00\n31.02.2026;Bus;-2.00;8.00\n"

      assert {:error, "csv_invalid_cell:5:date:Datum" = code} = CsvStatement.parse(csv, "CHF")
      assert CsvStatement.describe(code) =~ "row 5: the “Datum” value is not a date"

      csv = "Date,Description,Amount,Balance\n2026-10-03,SBB,12 CHF,1.00\n"
      assert {:error, "csv_invalid_cell:2:number:Amount"} = CsvStatement.parse(csv, "CHF")

      csv = "Date,Description,Debit,Credit,Balance\n2026-10-03,SBB,,,1.00\n"
      assert {:error, "csv_invalid_cell:2:empty:Debit" = code} = CsvStatement.parse(csv, "CHF")
      assert CsvStatement.describe(code) == "row 2 has no “Debit” value"

      csv = "Date,Description,Amount,Balance,Exchange To\n2026-10-03,SBB,-1.00,1.00,Euro\n"

      assert {:error, "csv_invalid_cell:2:currency:Exchange To" = code} =
               CsvStatement.parse(csv, "CHF")

      assert CsvStatement.describe(code) =~ "is not a currency code like CHF"

      csv = "Date,Description,Debit,Credit,Balance\n2026-10-03,SBB,1.00,2.00,1.00\n"
      assert {:error, "csv_both_amounts:2"} = CsvStatement.parse(csv, "CHF")
    end

    test "missing columns name only the missing keys, never unrecognized cells or PII" do
      csv = "Datum;Text;Wert;Referenz 4711;Jane Doe\n01.10.2026;Kaffee;-4.50;x;y\n"

      assert {:error, "csv_missing_columns:amount" = code} = CsvStatement.parse(csv, "CHF")
      assert CsvStatement.describe(code) == "no amount (or debit and credit) column was found"

      csv = "Date,Description,Amount\n2026-10-03,SBB,-42.00\n"

      assert {:error, "csv_missing_columns:balance" = code} = CsvStatement.parse(csv, "CHF")
      assert CsvStatement.describe(code) == "no running balance column was found"

      for csv <- [
            "01.10.2026;Migros;-10.00;90.00\n14.10.2026;Dr. Smith, Lab, Bloodwork, Rx;-250.00;-160.00\n",
            "CARD-1,10/20/2026,Hotel Roma,CHF -42.00,CHF 100.00\n",
            "Kontoinhaber;Jane Doe;Währung;CHF\n01.10.2026;Migros;-10.00;90.00\n",
            "05.10.2026;Jane Doe;Gutschrift (Bonus);-25.00;65.00\n",
            "Datum;Text;Betrag (Jane Doe);Saldo\n01.10.2026;Kaffee;-4.50;10.00\n"
          ] do
        assert {:error, code} = CsvStatement.parse(csv, "CHF")
        refute code =~ "Jane Doe"
        refute code =~ "Dr. Smith"
        refute code =~ "Hotel Roma"
        refute code =~ "Bonus"
      end

      assert CsvStatement.describe("csv_missing_columns:date,description,amount") ==
               "no date, description, or amount (or debit and credit) column was found"
    end

    test "a spreadsheet or other binary file is refused, a UTF-16 CSV is read" do
      assert {:error, "csv_not_text" = code} =
               CsvStatement.parse("PK\x03\x04\0\0Date,Description,Amount\n", "CHF")

      assert CsvStatement.describe(code) =~ "not a text CSV"

      utf16 =
        <<0xFF, 0xFE>> <>
          :unicode.characters_to_binary(
            "Date,Description,Amount,Balance\n2026-10-03,Café,-1.00,9.00\n",
            :unicode,
            {:utf16, :little}
          )

      assert {:ok, %ParsedStatement.Page{lines: [%{description: "Café"}]}} =
               CsvStatement.parse(utf16, "CHF")
    end

    test "mixed currencies, no balances, and no rows" do
      csv =
        "Date,Description,Amount,Currency,Balance\n2026-10-03,A,-1.00,CHF,\n2026-10-04,B,-1.00,EUR,\n"

      assert {:error, "csv_mixed_currencies:2,3" = code} = CsvStatement.parse(csv, "CHF")
      assert CsvStatement.describe(code) =~ "rows 2 and 3 are in different currencies"

      csv = "Date,Description,Amount,Saldo\n2026-10-03,A,-1.00,\n"
      assert {:error, "csv_no_balances:Saldo"} = CsvStatement.parse(csv, "CHF")

      assert {:error, "csv_no_rows"} =
               CsvStatement.parse("Date,Description,Amount,Balance\n", "CHF")
    end

    test "other codes are left to other describers" do
      assert CsvStatement.describe("ocr_upload_failed:http_503") == nil
    end
  end

  describe "properties" do
    property "parse/2 never raises or leaks cell values into failure_code across malformed shapes" do
      check all(
              secret <- StreamData.string(:alphanumeric, min_length: 1, max_length: 16),
              sep <- StreamData.member_of([",", ";", "\t"]),
              shape <-
                StreamData.member_of([
                  :preamble_with_known_label,
                  :parenthetical_header,
                  :headerless_synonym,
                  :bad_date_cell,
                  :bad_amount_cell,
                  :broken_balance,
                  :raw_binary
                ]),
              extra <- StreamData.binary(max_length: 40)
            ) do
        canary = "SECRET-" <> secret
        amount = "98765.43"

        csv =
          case shape do
            :preamble_with_known_label ->
              Enum.join(["Kontoinhaber", canary, "Währung", "CHF"], sep) <>
                "\n" <> Enum.join(["01.10.2026", canary, "-#{amount}", amount], sep) <> "\n"

            :parenthetical_header ->
              Enum.join(["Datum", "Text", "Betrag (#{canary})", "Saldo"], sep) <>
                "\n" <> Enum.join(["01.10.2026", canary, "-#{amount}", amount], sep) <> "\n"

            :headerless_synonym ->
              Enum.join(
                ["05.10.2026", canary, "Gutschrift (#{canary})", "-#{amount}", amount],
                sep
              ) <>
                "\n"

            :bad_date_cell ->
              Enum.join(["Date", "Description", "Amount", "Balance"], sep) <>
                "\n" <> Enum.join([canary, canary, "-#{amount}", amount], sep) <> "\n"

            :bad_amount_cell ->
              Enum.join(["Date", "Description", "Amount", "Balance"], sep) <>
                "\n" <> Enum.join(["2026-10-03", canary, canary, amount], sep) <> "\n"

            :broken_balance ->
              Enum.join(["Date", "Description", "Amount", "Balance"], sep) <>
                "\n" <>
                Enum.join(["2026-10-03", canary, "-10.00", "100.00"], sep) <>
                "\n" <> Enum.join(["2026-10-04", canary, "-10.00", amount], sep) <> "\n"

            :raw_binary ->
              canary <> extra
          end

        assert {:error, code} = CsvStatement.parse(csv, "CHF")
        refute code =~ "SECRET-"
        refute code =~ "98765"
        refute String.contains?(code, <<0>>)
        assert length(String.codepoints(code)) <= 255

        description = Statements.describe_failure(code)
        assert description != ""
        assert description != "an unexpected error"
      end
    end

    property "parse/2 recovers exact opening/closing balances and chronological lines in either order" do
      tx_gen =
        StreamData.tuple({
          StreamData.integer(0..27),
          StreamData.filter(StreamData.integer(-50_000..50_000), &(&1 != 0))
        })

      check all(
              opening <- StreamData.integer(-200_000..200_000),
              txs <- StreamData.list_of(tx_gen, min_length: 1, max_length: 12),
              newest_first? <- StreamData.boolean()
            ) do
        chronological =
          txs
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.with_index(1)

        {rows, closing} =
          Enum.map_reduce(chronological, opening, fn {{day_offset, cents}, seq}, running ->
            next = running + cents
            date = Date.add(~D[2026-10-01], day_offset)
            time = Time.add(~T[08:00:00], seq * 60, :second)
            dt = "#{Date.to_iso8601(date)} #{Time.to_iso8601(time)}"
            {%{date: date, dt: dt, cents: cents, balance: next, desc: "Tx #{seq}"}, next}
          end)

        printed = if newest_first?, do: Enum.reverse(rows), else: rows

        body =
          Enum.map_join(printed, "\n", fn r ->
            "#{Date.to_iso8601(r.date)},#{r.dt},#{r.desc},#{fmt(r.cents)},#{fmt(r.balance)}"
          end)

        csv = "Date,Date Time,Description,Amount,Running Balance\n" <> body <> "\n"

        assert {:ok, %ParsedStatement.Page{} = page} = CsvStatement.parse(csv, "CHF")
        assert page.opening_balance_cents == opening
        assert page.closing_balance_cents == closing
        assert Enum.map(page.lines, & &1.description) == Enum.map(rows, & &1.desc)
      end
    end
  end

  defp fmt(cents) do
    sign = if cents < 0, do: "-", else: ""
    abs = abs(cents)

    "#{sign}#{div(abs, 100)}.#{abs |> rem(100) |> Integer.to_string() |> String.pad_leading(2, "0")}"
  end
end
