defmodule ZaimuTomoWeb.MatterLiveTest do
  use ZaimuTomoWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ZaimuTomo.AccountsFixtures, only: [user_scope_fixture: 0]
  import ZaimuTomo.DocumentsFixtures, only: [document_fixture: 2]
  import ZaimuTomo.IntelligenceFixtures

  alias ZaimuTomo.Matters

  setup :register_and_log_in_user
  setup :disable_langfuse

  test "unauthenticated requests to /matters redirect to log in" do
    for path <- [~p"/matters", ~p"/matters/1"] do
      conn = get(Phoenix.ConnTest.build_conn(), path)
      assert redirected_to(conn) == ~p"/users/log-in"
    end
  end

  describe "Index" do
    test "lists only current user's matters, creates a matter, and marks sidebar active", %{
      conn: conn,
      scope: scope
    } do
      matter = matter_fixture(scope, %{title: "Zurich Income Tax"})
      other_scope = user_scope_fixture()
      foreign = matter_fixture(other_scope, %{title: "Secret Foreign Matter"})

      {:ok, view, html} = live(conn, ~p"/matters")

      assert has_element?(view, "#matter-#{matter.id}", "Zurich Income Tax")
      refute has_element?(view, "#matter-#{foreign.id}")
      refute html =~ "Secret Foreign Matter"

      assert html
             |> LazyHTML.from_document()
             |> LazyHTML.query(~s(a.nav-item.active[href="/matters"]))
             |> Enum.count() == 1

      view |> element("#new-matter-toggle") |> render_click()

      assert {:error, {:live_redirect, %{to: "/matters/" <> _id}}} =
               view
               |> form("#matter-create-form",
                 financial_matter: %{
                   title: "Health Insurance 2026",
                   kind: "insurance",
                   issuer: "CSS"
                 }
               )
               |> render_submit()
    end
  end

  describe "Show timeline and controls" do
    test "renders Swiss tax timeline distinguishing 2025 reconciliation and 2026 provisional bill with confirm/reject/link/unlink",
         %{conn: conn, scope: scope} do
      %{matter: matter, final_2025: final_2025, provisional_2026: provisional_2026} =
        swiss_tax_corpus_fixture(scope)

      suggested_doc = document_fixture(scope, %{filename: "suggested-reminder.pdf"})

      {:ok, suggested_link} =
        Matters.suggest_matter_document(scope, matter.id, suggested_doc.id, %{role: "reminder"})

      unlinked_doc = document_fixture(scope, %{filename: "manual-attach.pdf"})

      {:ok, view, html} = live(conn, ~p"/matters/#{matter}")

      assert html =~ "Zurich Taxes 2025–2026"
      assert has_element?(view, "#timeline-doc-#{final_2025.document.id}", "Reconciliation")
      assert has_element?(view, "#timeline-doc-#{final_2025.document.id}", "Tax year 2025")

      assert has_element?(
               view,
               "#timeline-doc-#{provisional_2026.document.id}",
               "Provisional tax bill"
             )

      assert has_element?(view, "#timeline-doc-#{provisional_2026.document.id}", "Tax year 2026")
      assert has_element?(view, "#timeline-doc-#{suggested_doc.id}", "Suggested")

      # Confirm suggested link
      view |> element("#confirm-matter-link-#{suggested_link.id}") |> render_click()
      assert has_element?(view, "#timeline-doc-#{suggested_doc.id}", "Confirmed")

      # Unlink document
      view |> element("#unlink-matter-doc-#{suggested_doc.id}") |> render_click()
      refute has_element?(view, "#timeline-doc-#{suggested_doc.id}")

      # Manual link another document
      view
      |> form("#matter-link-document-form",
        link: %{document_id: unlinked_doc.id, role: "correspondence"}
      )
      |> render_submit()

      assert has_element?(view, "#timeline-doc-#{unlinked_doc.id}", "Correspondence")
    end

    test "returns 404 (NoResultsError) for a foreign matter ID", %{conn: conn} do
      foreign_scope = user_scope_fixture()
      foreign_matter = matter_fixture(foreign_scope, %{title: "Private"})

      assert_raise Ecto.NoResultsError, fn ->
        live(conn, ~p"/matters/#{foreign_matter}")
      end
    end
  end
end
