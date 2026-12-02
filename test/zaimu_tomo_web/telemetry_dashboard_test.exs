defmodule ZaimuTomoWeb.TelemetryDashboardTest do
  use ZaimuTomoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ZaimuTomo.AccountsFixtures

  alias ZaimuTomo.Accounts
  alias ZaimuTomoWeb.UserAuth

  setup do
    previous = Application.get_env(:zaimu_tomo, :admin_emails)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:zaimu_tomo, :admin_emails)
      else
        Application.put_env(:zaimu_tomo, :admin_emails, previous)
      end
    end)

    :ok
  end

  describe "/admin/dashboard access control" do
    test "redirects unauthenticated visitors to sign in and stores return path", %{conn: conn} do
      conn = get(conn, ~p"/admin/dashboard")
      assert redirected_to(conn) == ~p"/users/log-in"
      assert get_session(conn, :user_return_to) == "/admin/dashboard"
    end

    test "fails closed with 403 when ADMIN_EMAILS is unset", %{conn: conn} do
      Application.put_env(:zaimu_tomo, :admin_emails, [])
      user = user_fixture()

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/admin/dashboard")

      assert html_response(conn, 403) =~ "Forbidden"
    end

    test "returns 403 for a signed-in user not on the admin allowlist", %{conn: conn} do
      Application.put_env(:zaimu_tomo, :admin_emails, ["operator@example.com"])
      user = user_fixture(%{email: "regular@example.com"})

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/admin/dashboard")

      assert html_response(conn, 403) =~ "Forbidden"
    end

    test "renders LiveDashboard and Metrics/Ecto Stats tabs for an allowlisted admin (case-insensitive)",
         %{conn: conn} do
      Application.put_env(:zaimu_tomo, :admin_emails, [" Operator@Example.com "])
      admin = user_fixture(%{email: "operator@example.com"})
      conn = log_in_user(conn, admin)

      {:ok, _view, html} =
        conn
        |> live(~p"/admin/dashboard")
        |> follow_redirect(conn, "/admin/dashboard/home")

      assert html =~ "ZaimuTomo"
      assert html =~ "Ecto Stats"
      assert html =~ "OS Data"

      {:ok, _view, os_mon_html} = live(conn, "/admin/dashboard/os_mon")
      assert os_mon_html =~ "Memory"
      assert os_mon_html =~ "Disk"

      {:ok, _view, metrics_html} =
        conn
        |> live("/admin/dashboard/metrics")
        |> follow_redirect(conn)

      assert metrics_html =~ "Oban"
      assert metrics_html =~ "Pipeline"
      assert metrics_html =~ "Database"
      assert metrics_html =~ "Host"
    end

    test "shows the System Telemetry sidebar link only to admins", %{conn: conn} do
      Application.put_env(:zaimu_tomo, :admin_emails, ["operator@example.com"])

      regular = user_fixture(%{email: "regular@example.com"})
      {:ok, _view, regular_html} = conn |> log_in_user(regular) |> live(~p"/")
      refute regular_html =~ ~s(href="/admin/dashboard")

      admin = user_fixture(%{email: "operator@example.com"})
      {:ok, _view, admin_html} = conn |> log_in_user(admin) |> live(~p"/")
      assert admin_html =~ ~s(href="/admin/dashboard")
    end
  end

  describe "UserAuth.on_mount(:require_admin, ...)" do
    test "halts and redirects unauthenticated sessions to sign in" do
      socket = %Phoenix.LiveView.Socket{
        endpoint: ZaimuTomoWeb.Endpoint,
        assigns: %{__changed__: %{}, flash: %{}}
      }

      {:halt, updated_socket} = UserAuth.on_mount(:require_admin, %{}, %{}, socket)
      assert {:redirect, %{to: "/users/log-in"}} = updated_socket.redirected
    end

    test "halts and redirects signed-in non-admins to /" do
      Application.put_env(:zaimu_tomo, :admin_emails, ["operator@example.com"])
      user = user_fixture(%{email: "regular@example.com"})
      token = Accounts.generate_user_session_token(user)

      socket = %Phoenix.LiveView.Socket{
        endpoint: ZaimuTomoWeb.Endpoint,
        assigns: %{__changed__: %{}, flash: %{}}
      }

      {:halt, updated_socket} =
        UserAuth.on_mount(:require_admin, %{}, %{"user_token" => token}, socket)

      assert {:redirect, %{to: "/"}} = updated_socket.redirected
    end

    test "continues for allowlisted admin sessions" do
      Application.put_env(:zaimu_tomo, :admin_emails, ["operator@example.com"])
      admin = user_fixture(%{email: "operator@example.com"})
      token = Accounts.generate_user_session_token(admin)

      socket = %Phoenix.LiveView.Socket{
        endpoint: ZaimuTomoWeb.Endpoint,
        assigns: %{__changed__: %{}, flash: %{}}
      }

      {:cont, updated_socket} =
        UserAuth.on_mount(:require_admin, %{}, %{"user_token" => token}, socket)

      assert updated_socket.assigns.current_scope.user.id == admin.id
    end
  end
end
