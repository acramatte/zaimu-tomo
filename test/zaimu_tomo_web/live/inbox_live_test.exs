defmodule ZaimuTomoWeb.InboxLiveTest do
  @moduledoc """
  The inbox: /inbox opens the first document that needs the user on its
  invoice page with the review queue beside it, and finishing one invoice
  moves on to the next without going back to Documents.
  """
  use ZaimuTomoWeb.ConnCase

  import Phoenix.LiveViewTest
  import ZaimuTomo.DocumentsFixtures
  import ZaimuTomo.ReviewFixtures

  alias ZaimuTomo.Accounting
  alias ZaimuTomo.Documents

  setup :register_and_log_in_user

  setup do
    original_config = Application.get_env(:zaimu_tomo, :langfuse)
    Application.put_env(:zaimu_tomo, :langfuse, enabled: false, environment: "test")

    on_exit(fn ->
      if original_config,
        do: Application.put_env(:zaimu_tomo, :langfuse, original_config),
        else: Application.delete_env(:zaimu_tomo, :langfuse)
    end)

    :ok
  end

  @booking %{"category" => "Office", "need_or_want" => "need"}

  defp to_check(scope, filename) do
    document = document_fixture(scope, %{filename: filename})

    document
    |> extracted_content_fixture(scope.user, %{
      extracted_data: %{
        amount_to_pay_cents: 4200,
        invoice_date: "2026-05-08",
        invoice_number: filename,
        currency: "CHF",
        reason_for_payment: "Office supplies",
        issuer: "Issuer #{filename}"
      }
    })
    |> pending_review_fixture()

    document
  end

  defp inbox_path(document), do: ~p"/documents/#{document}?from=inbox"

  test "an empty inbox says nothing needs the user", %{conn: conn, scope: scope, user: user} do
    document = document_fixture(scope)
    document |> extracted_content_fixture(user) |> approved_review_fixture(user) |> book(user)

    {:ok, live, _html} = live(conn, ~p"/inbox")

    assert has_element?(live, "#inbox-empty", "All caught up. Good job!")
    assert has_element?(live, ~s(#inbox-empty img[alt="The ZaimuTomo tanuki"]))
  end

  test "/inbox opens the newest document to act on, with the queue beside it", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    older = to_check(scope, "older.pdf")
    failed = document_fixture(scope, %{filename: "failed.pdf"})
    extracted_content_fixture(failed, user, %{status: "failed"})
    posted = document_fixture(scope, %{filename: "posted.pdf"})
    posted |> extracted_content_fixture(user) |> approved_review_fixture(user) |> book(user)
    # Still processing (its OCR job is enqueued): nothing to act on yet.
    {:ok, processing} =
      Documents.create_document(scope, %{
        filename: "processing.pdf",
        object_key: "documents/p.pdf"
      })

    assert {:error, {:live_redirect, %{to: to}}} = live(conn, ~p"/inbox")
    assert to == inbox_path(failed)

    {:ok, live, _html} = live(conn, to)

    assert has_element?(live, "#inbox-position", "1 of 2")
    assert has_element?(live, "#inbox-item-#{failed.id}[aria-current=page]", "retry it")
    assert has_element?(live, "#inbox-item-#{older.id}")
    refute has_element?(live, "#inbox-item-#{posted.id}")
    refute has_element?(live, "#inbox-item-#{processing.id}")
    assert has_element?(live, ~s([data-inbox-next][href="#{inbox_path(older)}"]))
    refute has_element?(live, "[data-inbox-prev]")
  end

  test "posting goes on to the next invoice in the queue", %{conn: conn, scope: scope} do
    last = to_check(scope, "last.pdf")
    middle = to_check(scope, "middle.pdf")
    first = to_check(scope, "first.pdf")

    # Start in the middle: the next one is below it, not the top of the queue.
    {:ok, live, _html} = live(conn, inbox_path(middle))
    assert has_element?(live, "#inbox-position", "2 of 3")
    assert has_element?(live, "#post-invoice", "Post & next")

    assert {:error, {:live_redirect, %{to: to, flash: _}}} =
             live |> form("#invoice-form", invoice: @booking) |> render_submit()

    assert to == inbox_path(last)

    {:ok, live, _html} = live(conn, to)
    assert has_element?(live, "#inbox-position", "2 of 2")
    refute has_element?(live, "#inbox-item-#{middle.id}")

    # From the bottom, the queue wraps to the top.
    assert {:error, {:live_redirect, %{to: to}}} =
             live |> form("#invoice-form", invoice: @booking) |> render_submit()

    assert to == inbox_path(first)

    # The last invoice posts as usual, then the inbox is empty.
    {:ok, live, _html} = live(conn, to)
    assert has_element?(live, "#post-invoice", "Post to journal")

    assert {:error, {:live_redirect, %{to: "/inbox"}}} =
             live |> form("#invoice-form", invoice: @booking) |> render_submit()
  end

  test "rejecting goes on to the next invoice", %{conn: conn, scope: scope} do
    other = to_check(scope, "other.pdf")
    rejected = to_check(scope, "rejected.pdf")

    {:ok, live, _html} = live(conn, inbox_path(rejected))
    live |> element("button[phx-click=show_rejection_form]") |> render_click()

    assert {:error, {:live_redirect, %{to: to}}} =
             live
             |> form("#rejection_form", review_decision: %{rejection_reason: "Not mine"})
             |> render_submit()

    assert to == inbox_path(other)
  end

  test "an invoice opened outside the inbox shows no queue and stays put", %{
    conn: conn,
    scope: scope
  } do
    document = to_check(scope, "alone.pdf")
    to_check(scope, "another.pdf")

    {:ok, live, _html} = live(conn, ~p"/documents/#{document}")
    refute has_element?(live, "#inbox-queue")
    assert has_element?(live, "#post-invoice", "Post to journal")

    live |> form("#invoice-form", invoice: @booking) |> render_submit()

    assert has_element?(live, "#invoice-status .pill", "Posted")
  end

  defp book(review, user) do
    {:ok, entry} = Accounting.get_journal_entry_for_decision(review.id)
    {:ok, _} = Accounting.post_entry(entry, user.id, "Office", "need")
  end
end
