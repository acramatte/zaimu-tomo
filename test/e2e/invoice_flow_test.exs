defmodule ZaimuTomoWeb.E2E.InvoiceFlowTest do
  @moduledoc """
  The core promise in a real browser: sign in, upload an invoice, let OCR,
  extraction, and verification run through Oban, check and correct the
  extracted fields, post the invoice, and find it in the journal.

  Only the AI providers are faked (`ZaimuTomo.E2E.FakeAI`); the LiveViews,
  uploads, storage adapter, Oban jobs, HTTP clients, and database are real.
  Run with `RUN_E2E=true mix test test/e2e`.
  """
  use PhoenixTest.Playwright.Case, async: false
  use ZaimuTomoWeb, :verified_routes

  import ZaimuTomo.AccountsFixtures

  alias PlaywrightEx.Frame
  alias ZaimuTomo.E2E.FakeAI

  @moduletag :e2e

  @invoice %{
    issuer: "Papeterie Zumstein AG",
    amount_to_pay_cents: 12_340,
    currency: "CHF",
    invoice_date: "2026-11-20",
    invoice_number: "R-2026-881",
    reason_for_payment: "Printer paper and toner"
  }

  setup do
    FakeAI.start!(&start_supervised!/1)
    FakeAI.answer(@invoice, "needs_review")
    user = user_fixture() |> set_password()
    %{user: user}
  end

  test "upload, process, check a flagged extraction, correct, and post an invoice to the journal",
       %{conn: conn, user: user} do
    conn
    |> log_in(user)
    |> visit(~p"/documents/new")
    |> assert_has("body .phx-connected")
    |> attach_document(fixture_path("invoice.pdf"))
    |> assert_has(".upload-entry", text: "invoice.pdf")
    |> click_button("Save Document")
    |> assert_has("[id^='documents-'] .pill.processing")
    |> tap(fn _ -> drain_processing() end)
    # The open list updates live when processing finishes; no reload.
    |> refute_has("[id^='documents-'] .pill.processing")
    |> click_link("Open invoice")
    # The separate VerificationJob ran and its flag reaches the reviewer.
    |> assert_has("section", text: "Verifier flagged this extraction")
    |> assert_has("section", text: "Checked against the OCR text.")
    |> assert_has("#invoice-form input[name='invoice[issuer]'][value='Papeterie Zumstein AG']")
    |> assert_has("#invoice-form input[name='invoice[amount]'][value='123.40']")
    |> fill_in("Amount", with: "132.40")
    |> fill_in("Comment", with: "Toner was billed twice on the scan")
    |> fill_in("Budget category", with: "Office")
    |> select("Need or want", option: "Need", exact: false)
    |> click_button("Post to journal")
    |> assert_has("#invoice-posted", text: "Amount corrected: 123.40 → 132.40")
    |> click_link("Open in journal")
    |> assert_has("main", text: "Papeterie Zumstein AG")
    |> assert_has("main", text: "132.40")
  end

  defp log_in(conn, user) do
    conn
    |> visit(~p"/users/log-in")
    # Filling before LiveView connects loses the input on the connected render.
    |> assert_has("body .phx-connected")
    |> fill_in("Email", with: user.email)
    |> fill_in("Password", with: valid_user_password())
    |> click_button("Sign in")
    |> assert_has("body .phx-connected")
    |> refute_has("#login_form_password")
  end

  # The live file input has no visible label, so set the file directly.
  defp attach_document(conn, path) do
    {:ok, _} =
      Frame.set_input_files(conn.frame_id,
        selector: "#document-form input[type=file]",
        local_paths: [path],
        timeout: 5_000
      )

    conn
  end

  # Oban runs in :manual testing mode: run OCR, then the verification job it
  # enqueues, in this process so they share the browser's sandbox.
  defp drain_processing do
    assert %{failure: 0, discard: 0} =
             Oban.drain_queue(queue: :documents, with_recursion: true)
  end

  defp fixture_path(name), do: Path.expand("fixtures/#{name}", __DIR__)
end
