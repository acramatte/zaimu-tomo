defmodule ZaimuTomoWeb.NotificationLiveTest do
  use ZaimuTomoWeb.ConnCase

  import Phoenix.LiveViewTest
  import ZaimuTomo.AccountsFixtures
  import ZaimuTomo.DocumentsFixtures

  alias ZaimuTomo.DocumentProcessing
  alias ZaimuTomo.DocumentProcessing.Worker
  alias ZaimuTomo.Notifications

  setup :register_and_log_in_user

  defp bell(conn) do
    {:ok, view, _} = live(conn, ~p"/")
    find_live_child(view, "notifications")
  end

  test "only an explicit admin send invites eligible users once and opens the right archive", %{
    conn: conn,
    scope: scope
  } do
    year = Date.utc_today().year - 1
    ZaimuTomo.ReviewFixtures.journal_entry_fixture(scope, %{invoice_date: "#{year}-12-31"})
    ZaimuTomo.ReviewFixtures.journal_entry_fixture(scope, %{invoice_date: "#{year}-01-01"})
    view = bell(conn)
    admin = user_scope_fixture()
    previous = Application.fetch_env!(:zaimu_tomo, :admin_emails)
    on_exit(fn -> Application.put_env(:zaimu_tomo, :admin_emails, previous) end)
    Application.put_env(:zaimu_tomo, :admin_emails, [admin.user.email])
    publisher = build_conn() |> log_in_user(admin.user)
    path = ~p"/admin/year-in-review/notify"
    params = %{"review_year" => to_string(year)}
    assert conn |> post(path, params) |> response(403)
    assert publisher |> post(path, review_year: to_string(year + 1)) |> response(422)

    assert publisher |> get(~p"/admin/year-in-review") |> html_response(200) =~
             "1 eligible to notify"

    assert Notifications.unread_count(scope) == 0

    assert publisher |> post(path, params) |> redirected_to() ==
             ~p"/admin/year-in-review"

    assert has_element?(view, "#bell .count", "1")
    assert publisher |> post(path, params) |> response(302)
    assert Notifications.unread_count(admin) == 0
    assert Notifications.review_delivery(year) == %{year: year, pending: 0, sent: 1}
    assert [%{review_year: ^year}] = Notifications.list(scope, false, 10)
    view |> element("#bell") |> render_click()
    view |> element("[phx-click=open]", "Explore my year") |> render_click()
    assert_redirect(view, ~p"/year-in-review?year=#{year}")
    assert Notifications.unread_count(scope) == 0
  end

  test "only terminal failures alert the owner; retry clears the issue", %{
    conn: conn,
    scope: scope
  } do
    doc = document_fixture(scope, filename: "invoice.pdf")
    view = bell(conn)
    DocumentProcessing.broadcast_event(:attempt_failed, scope.user.id, %{document_id: doc.id})
    assert Notifications.unread_count(scope) == 0
    assert {:ok, _} = Worker.persist_and_emit_failure(doc, {:ocr_upload_failed, :enoent})
    assert has_element?(view, ".notice-alert", "Invoice processing failed")
    view |> element("#bell") |> render_click()
    assert has_element?(view, ".notice", doc.filename)
    assert Notifications.unread_count(user_scope_fixture()) == 0
    assert {:ok, _} = DocumentProcessing.retry_document(scope, doc)
    assert has_element?(view, ".notice-empty")
  end

  test "read state follows the recipient across tabs", %{conn: conn, scope: scope} do
    other = user_scope_fixture()
    {:ok, private} = Notifications.remind(other, %{title: "Private", body: "Other account"})
    view = bell(conn)
    tab = bell(conn)
    {:ok, note} = Notifications.remind(scope, %{title: "Reconcile", body: "November"})
    view |> element("#bell") |> render_click()
    refute has_element?(view, ".notice", "Private")
    view |> element("[phx-value-filter=unread]") |> render_click()
    view |> element("#notice-#{note.id} .notice-read") |> render_click()
    assert has_element?(view, ".notice-empty")
    refute has_element?(tab, "#bell .count")
    Notifications.mark_read(scope, private.id)
    assert Notifications.unread_count(other) == 1
    assert [%{read: true}] = Notifications.list(scope, false, 10)
  end

  test "only admins can publish, with independent read state per recipient", %{
    conn: conn,
    scope: scope
  } do
    attrs = %{"title" => "Year in Review", "body" => "Coming soon"}
    view = bell(conn)
    view |> element("#bell") |> render_click()
    refute has_element?(view, "[phx-click=compose]")
    render_click(view, "compose")
    render_submit(view, "publish", attrs)
    assert Notifications.unread_count(scope) == 0

    admin = user_scope_fixture()
    previous = Application.fetch_env!(:zaimu_tomo, :admin_emails)
    on_exit(fn -> Application.put_env(:zaimu_tomo, :admin_emails, previous) end)
    Application.put_env(:zaimu_tomo, :admin_emails, [admin.user.email])
    publisher = build_conn() |> log_in_user(admin.user) |> bell()
    publisher |> element("#bell") |> render_click()
    publisher |> element("[phx-click=compose]") |> render_click()
    publisher |> form("#announcement", %{attrs | "title" => " "}) |> render_submit()
    assert has_element?(publisher, "[role=alert]")
    publisher |> form("#announcement", attrs) |> render_submit()
    assert has_element?(view, ".notice", "Year in Review")
    view |> element("[phx-value-id=all]") |> render_click()
    assert Notifications.unread_count(scope) == 0
    assert Notifications.unread_count(admin) == 1
  end
end
