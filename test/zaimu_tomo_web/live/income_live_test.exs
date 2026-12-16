defmodule ZaimuTomoWeb.IncomeLiveTest do
  use ZaimuTomoWeb.ConnCase

  import Phoenix.LiveViewTest
  import ZaimuTomo.ReviewFixtures

  alias ZaimuTomo.AccountsFixtures
  alias ZaimuTomo.Income
  alias ZaimuTomo.Payslips
  alias ZaimuTomo.Payslips.Payslip
  alias ZaimuTomo.Repo
  alias ZaimuTomo.Storage.Memory

  setup :register_and_log_in_user

  defp submit(view, params) do
    view |> form("#income-form", income_record: params) |> render_submit()
  end

  test "adds, edits, and deletes a month of income", %{conn: conn, scope: scope} do
    {:ok, view, _html} = live(conn, ~p"/income")
    assert has_element?(view, "#income-empty")

    submit(view, %{
      "month" => "2026-03",
      "source" => "Acme AG",
      "currency" => "CHF",
      "gross" => "8000",
      "social_contributions" => "700.40",
      "withholding_tax" => ""
    })

    assert has_element?(view, "#flash-info", "Income saved.")
    [record] = Income.list_income_records(scope)
    assert record.month == ~D[2026-03-01]
    assert record.withholding_tax_cents == 0
    assert has_element?(view, "#income-#{record.id}", "CHF 7,299.60")

    view |> element("#edit-income-#{record.id}") |> render_click()

    assert has_element?(
             view,
             ~s(#income-form input[name="income_record[month]"][value="2026-03"])
           )

    assert has_element?(
             view,
             ~s(#income-form input[name="income_record[gross]"][value="8000.00"])
           )

    html = view |> form("#income-form", income_record: %{"source" => ""}) |> render_change()
    assert html =~ "can&#39;t be blank"

    # Clearing a deduction removes it, even below the old deductions' total.
    submit(view, %{"source" => "Acme AG", "gross" => "500", "social_contributions" => ""})

    assert [%{id: id, gross_cents: 50_000, social_contributions_cents: 0}] =
             Income.list_income_records(scope)

    assert id == record.id
    assert has_element?(view, "#income-#{record.id}", "CHF 500.00")

    view |> element("#delete-income-#{record.id}") |> render_click()
    assert Income.list_income_records(scope) == []
    assert has_element?(view, "#income-empty")
  end

  test "shows why a month cannot be saved", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/income")

    html =
      submit(view, %{
        "month" => "2026-03",
        "source" => "Acme AG",
        "currency" => "CHF",
        "gross" => "100",
        "social_contributions" => "150"
      })

    assert html =~ "must be at least the contributions and tax withheld"

    html = submit(view, %{"gross" => "21474836.48", "social_contributions" => ""})
    assert html =~ "is too large"
  end

  describe "payslips" do
    setup do
      Memory.reset()
      on_exit(&Memory.reset/0)
    end

    # Writes what ExtractJob would read and settles its job, without OCR.
    defp read_as_job_would(payslip, object) do
      payslip
      |> Payslip.read_changeset(object)
      |> Repo.update!()

      Repo.update_all(Oban.Job, set: [state: "completed"])
      Payslips.broadcast_updated(payslip)
    end

    test "uploads a payslip, then confirms the reviewed figures as income", %{
      conn: conn,
      scope: scope
    } do
      {:ok, view, _html} = live(conn, ~p"/income")

      view
      |> file_input("#payslip-upload-form", :payslip, [
        %{name: "lohn-11.pdf", content: "%PDF payslip", type: "application/pdf"}
      ])
      |> render_upload("lohn-11.pdf")

      view |> form("#payslip-upload-form") |> render_submit()
      assert has_element?(view, "#flash-info", "Payslip uploaded. Reading it now.")

      [%{payslip: payslip, status: :processing}] = Payslips.list_payslips(scope)

      view
      |> file_input("#payslip-upload-form", :payslip, [
        %{name: "again.pdf", content: "%PDF payslip", type: "application/pdf"}
      ])
      |> render_upload("again.pdf")

      view |> form("#payslip-upload-form") |> render_submit()
      assert has_element?(view, "#flash-info", "This payslip is already uploaded.")

      view
      |> file_input("#payslip-upload-form", :payslip, [
        %{name: "a.pdf", content: "%PDF a", type: "application/pdf"},
        %{name: "b.pdf", content: "%PDF b", type: "application/pdf"}
      ])
      |> render_upload("a.pdf")

      assert render(view) =~ "Upload one payslip at a time."
      assert has_element?(view, "#payslip-#{payslip.id}", "Reading the payslip")

      read_as_job_would(payslip, %{
        "employer" => "Acme AG",
        "month" => "2026-11",
        "currency" => "CHF",
        "gross_cents" => 845_000,
        "social_contributions_cents" => 109_385,
        "withholding_tax_cents" => 0,
        "net_paid_cents" => 735_615
      })

      assert has_element?(view, "#payslip-#{payslip.id}", "Needs review")
      # A read payslip is not income until it is confirmed.
      assert Income.list_income_records(scope) == []

      view |> element("#review-payslip-#{payslip.id}") |> render_click()
      assert has_element?(view, "#income-confirming", "lohn-11.pdf")

      assert has_element?(
               view,
               ~s(#income-form input[name="income_record[gross]"][value="8450.00"])
             )

      # The reviewer corrects the gross pay before confirming.
      submit(view, %{"gross" => "8500"})

      assert [%{payslip_id: payslip_id, gross_cents: 850_000, month: ~D[2026-11-01]} = record] =
               Income.list_income_records(scope)

      assert payslip_id == payslip.id
      assert has_element?(view, "#income-payslip-#{record.id}")
      assert has_element?(view, "#payslip-#{payslip.id}", "Confirmed")
      refute has_element?(view, "#review-payslip-#{payslip.id}")
    end

    test "closes a review whose payslip changes, and saves nothing stale", %{
      conn: conn,
      scope: scope
    } do
      path = Path.join(System.tmp_dir!(), "payslip-#{System.unique_integer([:positive])}.pdf")
      File.write!(path, "%PDF stale")
      {:ok, payslip} = Payslips.upload_payslip(scope, path, "stale.pdf")
      File.rm(path)

      read = %{
        "employer" => "Acme AG",
        "month" => "2026-11",
        "currency" => "CHF",
        "gross_cents" => 900_000,
        "social_contributions_cents" => 0,
        "withholding_tax_cents" => 0,
        "net_paid_cents" => 800_000
      }

      read_as_job_would(payslip, read)
      {:ok, view, _html} = live(conn, ~p"/income")
      view |> element("#review-payslip-#{payslip.id}") |> render_click()
      assert has_element?(view, "#income-confirming")

      # Read again elsewhere with other figures: the open review must close.
      read_as_job_would(Repo.reload!(payslip), %{read | "gross_cents" => 800_000})
      assert has_element?(view, "#flash-error", "This payslip changed, so its review was closed.")
      refute has_element?(view, "#income-confirming")

      # Confirmed from another tab while this one still shows the review.
      view |> element("#review-payslip-#{payslip.id}") |> render_click()
      fresh = Repo.reload!(payslip)
      {:ok, _} = Income.create_income_record(scope, Income.attrs_from_payslip(fresh), fresh)

      submit(view, %{"gross" => "8000"})
      assert has_element?(view, "#flash-error", "so nothing was saved")
      refute has_element?(view, "#income-confirming")
      assert [%{gross_cents: 800_000}] = Income.list_income_records(scope)
    end

    test "serves only the owner's payslip file", %{conn: conn, scope: scope} do
      path = Path.join(System.tmp_dir!(), "payslip-#{System.unique_integer([:positive])}.pdf")
      File.write!(path, "%PDF mine")
      {:ok, payslip} = Payslips.upload_payslip(scope, path, "mine.pdf")
      File.rm(path)

      conn = get(conn, ~p"/payslips/#{payslip.id}/file")
      assert response(conn, 200) == "%PDF mine"
      assert get_resp_header(conn, "content-disposition") == ["inline"]

      other = log_in_user(build_conn(), AccountsFixtures.user_fixture())
      assert other |> get(~p"/payslips/#{payslip.id}/file") |> response(404)
    end
  end

  describe "dashboard card" do
    test "asks for income until some is recorded this year", %{conn: conn, scope: scope} do
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#disposable-income-empty")

      # A month without pay is still recorded income.
      {:ok, _} =
        Income.create_income_record(scope, %{
          "month" => Date.utc_today(),
          "source" => "Acme AG",
          "currency" => "CHF",
          "gross" => "0"
        })

      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#disposable-income-empty")
      assert has_element?(view, "#disposable-income-month", "CHF 0.00")
    end

    test "shows gross pay after contributions and LAMal", %{conn: conn, scope: scope} do
      today = Date.utc_today()

      {:ok, _} =
        Income.create_income_record(scope, %{
          "month" => today,
          "source" => "Acme AG",
          "currency" => "CHF",
          "gross" => "6000",
          "social_contributions" => "600"
        })

      journal_entry_fixture(
        scope,
        %{invoice_date: Date.to_iso8601(today), amount_to_pay_cents: 40_000},
        mandatory_kind: "health_basic"
      )

      {:ok, view, _html} = live(conn, ~p"/")

      refute has_element?(view, "#disposable-income-empty")
      assert has_element?(view, "#disposable-income-month", "CHF 5,000.00")
      assert has_element?(view, "#disposable-health", "CHF −400.00")
      assert has_element?(view, "#disposable-savings-rate", "100%")
    end
  end
end
