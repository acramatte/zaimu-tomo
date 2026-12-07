defmodule ZaimuTomo.Statements.CsvStatementTest do
  use ExUnit.Case, async: true

  alias ZaimuTomo.Statements.CsvStatement

  # Wise's balance export: newest first, signed amounts, day-first dates.
  @wise """
  "TransferWise ID",Date,"Date Time",Amount,Currency,Description,"Payment Reference","Running Balance","Exchange From","Exchange To",Merchant,"Total fees","Exchange To Amount"
  CARD-3,20-10-2026,"20-10-2026 18:02:11.123",-25.00,CHF,"Card transaction of 27.00 EUR issued by Hotel Roma",,67.00,CHF,EUR,"Hotel Roma",0.00,27.00
  CONVERSION-2,10-10-2026,"10-10-2026 09:00:00.000",100.00,CHF,"Received money, with a comma",topup,92.00,EUR,CHF,,0.00,100.00
  CARD-1,03-10-2026,"03-10-2026 12:00:00.000",-42.00,CHF,"Card transaction of 42.00 CHF issued by SBB",,-8.00,,,SBB,0.00,
  """

  defp lines(page),
    do: Enum.map(page["lines"], &{&1["booking_date"], &1["direction"], &1["amount_cents"]})

  test "reads a newest-first export oldest first, with balances from the balance column" do
    assert {:ok, page} = CsvStatement.parse(@wise, "EUR")

    assert page["currency"] == "CHF"
    assert {page["period_start"], page["period_end"]} == {"2026-10-03", "2026-10-20"}
    # The balance before the oldest line, not the first printed one.
    assert {page["opening_balance_cents"], page["closing_balance_cents"]} == {3_400, 6_700}

    assert lines(page) == [
             {"2026-10-03", "debit", 4_200},
             {"2026-10-10", "credit", 10_000},
             {"2026-10-20", "debit", 2_500}
           ]

    assert Enum.at(page["lines"], 1)["description"] == "Received money, with a comma"
  end

  test "keeps the foreign amount of a row spent in another currency, unsigned" do
    assert {:ok, page} = CsvStatement.parse(@wise, "CHF")

    # A conversion into this balance ends in its own currency, so it has none.
    assert Enum.map(page["lines"], &{&1["original_amount_cents"], &1["original_currency"]}) ==
             [{nil, nil}, {nil, nil}, {2_700, "EUR"}]
  end

  test "reads foreign amounts under other banks' column names" do
    csv = """
    Buchungsdatum;Buchungstext;Betrag;Saldo;Originalbetrag;Originalwährung
    03.10.2026;Hotel Roma;-25.00;75.00;-27.00;eur
    """

    assert {:ok, %{"lines" => [line]}} = CsvStatement.parse(csv, "CHF")
    assert {line["original_amount_cents"], line["original_currency"]} == {2_700, "EUR"}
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

    assert {:ok, page} = CsvStatement.parse(csv, "CHF")

    assert {page["opening_balance_cents"], page["closing_balance_cents"]} ==
             {1_000_000, 1_376_550}

    assert lines(page) == [{"2026-10-01", "debit", 123_450}, {"2026-10-05", "credit", 500_000}]
    assert [%{"description" => "Migros Zürich", "value_date" => "2026-10-02"} | _] = page["lines"]
  end

  test "reads European decimal commas and trailing minus signs" do
    csv = """
    Datum;Text;Betrag;Saldo
    01.10.2026;Kaffee;1.234,50-;-1.234,50
    02.10.2026;Refund;0,50;-1.234,00
    """

    assert {:ok, page} = CsvStatement.parse(csv, "EUR")
    assert lines(page) == [{"2026-10-01", "debit", 123_450}, {"2026-10-02", "credit", 50}]
    assert {page["opening_balance_cents"], page["closing_balance_cents"]} == {0, -123_400}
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
      assert {:ok, page} = CsvStatement.parse(@same_day, "CHF")
      assert {page["opening_balance_cents"], page["closing_balance_cents"]} == {10_000, 10_000}
      assert Enum.map(page["lines"], & &1["description"]) == ["Top-up", "Spend"]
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
        {:ok, %{"lines" => [line]}} ->
          if line["direction"] == "debit", do: -line["amount_cents"], else: line["amount_cents"]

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

    test "ignore 0.00 in the unused one of a debit and a credit column" do
      csv = """
      Datum;Text;Belastung;Gutschrift;Saldo
      03.10.2026;SBB;42.00;0.00;58.00
      04.10.2026;Lohn;0,00;100,00;158.00
      """

      assert {:ok, page} = CsvStatement.parse(csv, "CHF")
      assert lines(page) == [{"2026-10-03", "debit", 4_200}, {"2026-10-04", "credit", 10_000}]
    end
  end

  # Codes name the spreadsheet row and the printed header, never a cell value.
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

    test "missing columns are named along with the headers the file has" do
      csv = "Datum;Text;Wert\n01.10.2026;Kaffee;-4.50\n"

      assert {:error, "csv_missing_columns:amount:Datum, Text, Wert" = code} =
               CsvStatement.parse(csv, "CHF")

      assert CsvStatement.describe(code) ==
               "no amount (or debit and credit) column was found; the file's columns are: Datum, Text, Wert"

      csv = "Date,Description,Amount\n2026-10-03,SBB,-42.00\n"

      assert {:error, "csv_missing_columns:balance:Date, Description, Amount"} =
               CsvStatement.parse(csv, "CHF")
    end

    test "a row that names no known column lists none of its cells" do
      for csv <- [
            # A data row whose description holds commas wins the comma split.
            "01.10.2026;Migros;-10.00;90.00\n14.10.2026;Dr. Smith, Lab, Bloodwork, Rx;-250.00;-160.00\n",
            # Dates and amounts the parser does not read.
            "CARD-1,10/20/2026,Hotel Roma,CHF -42.00,CHF 100.00\n",
            # A preamble with the holder and the IBAN.
            "Kontoinhaber;Jane Doe;IBAN;CH93 0076 2011 6238 5295 7;Privatkonto;CHF\n01.10.2026;Migros;-10.00;90.00\n"
          ] do
        assert {:error, "csv_missing_columns:date,description,amount:" = code} =
                 CsvStatement.parse(csv, "CHF")

        assert CsvStatement.describe(code) =~ "no row of the file names a known column"
      end
    end

    test "a header row lists only its cells that read like column names" do
      csv = "Datum;Text;Wert;Referenz 4711;Jane Doe\n01.10.2026;Kaffee;-4.50;x;y\n"

      assert {:error, "csv_missing_columns:amount:Datum, Text, Wert, Jane Doe"} =
               CsvStatement.parse(csv, "CHF")
    end

    test "a long header list is cut to 255 code points, as Postgres counts them" do
      # Decomposed accents, as macOS writes them: two code points per letter.
      names =
        for a <- ?a..?z, b <- ?a..?c, do: :unicode.characters_to_nfd_binary("Spalte é#{<<a, b>>}")

      csv = Enum.join(["Datum" | names], ",") <> "\n"

      assert {:error, code} = CsvStatement.parse(csv, "CHF")
      assert length(String.codepoints(code)) == 255
      assert CsvStatement.describe(code) =~ "Datum, Spalte éaa"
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

      assert {:ok, %{"lines" => [%{"description" => "Café"}]}} = CsvStatement.parse(utf16, "CHF")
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
end
