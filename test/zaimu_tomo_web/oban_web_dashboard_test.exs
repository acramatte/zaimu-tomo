defmodule ZaimuTomoWeb.ObanWebDashboardTest do
  use ZaimuTomoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ZaimuTomo.AccountsFixtures

  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomoWeb.ObanWebResolver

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

  describe "/admin/oban access control" do
    test "redirects unauthenticated visitors to sign in and stores return path", %{conn: conn} do
      conn = get(conn, ~p"/admin/oban")
      assert redirected_to(conn) == ~p"/users/log-in"
      assert get_session(conn, :user_return_to) == "/admin/oban"
    end

    test "fails closed with 403 when ADMIN_EMAILS is unset", %{conn: conn} do
      Application.put_env(:zaimu_tomo, :admin_emails, [])
      user = user_fixture()

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/admin/oban")

      assert html_response(conn, 403) =~ "Forbidden"
    end

    test "returns 403 for a signed-in user not on the admin allowlist", %{conn: conn} do
      Application.put_env(:zaimu_tomo, :admin_emails, ["operator@example.com"])
      user = user_fixture(%{email: "regular@example.com"})

      conn =
        conn
        |> log_in_user(user)
        |> get(~p"/admin/oban")

      assert html_response(conn, 403) =~ "Forbidden"
    end

    test "renders Oban Web without leaking hashed_password into data-phx-session and shows Jobs link",
         %{conn: conn} do
      Application.put_env(:zaimu_tomo, :admin_emails, ["operator@example.com"])

      admin =
        user_fixture(%{email: "operator@example.com"})
        |> set_password()

      assert is_binary(admin.hashed_password)
      conn = log_in_user(conn, admin)

      # Oban runs with testing: :manual in :test, which skips Sonar and Met.
      # Start them under ExUnit supervision for this test so Oban Web mounts cleanly.
      conf = %{Oban.config() | testing: :disabled}

      start_supervised!({Oban.Sonar, conf: conf, name: Oban.Registry.via(Oban, Oban.Sonar)})
      start_supervised!({Oban.Met, conf: conf})

      response_conn = get(conn, ~p"/admin/oban")
      body = html_response(response_conn, 200)

      assert [_, token] = Regex.run(~r/data-phx-session="([^"]+)"/, body)
      [_, payload_b64 | _] = String.split(token, ".")
      decoded_payload = Base.url_decode64!(payload_b64, padding: false)

      refute decoded_payload =~ "hashed_password"
      refute decoded_payload =~ admin.hashed_password

      {:ok, _view, html} = live(conn, ~p"/admin/oban")
      assert html =~ "Jobs"
      assert html =~ "Queues"

      {:ok, _view, app_html} = live(conn, ~p"/")
      assert app_html =~ ~s(href="/admin/oban")
    end

    test "hides Jobs link in sidebar for non-admins", %{conn: conn} do
      Application.put_env(:zaimu_tomo, :admin_emails, ["operator@example.com"])
      regular = user_fixture(%{email: "regular@example.com"})

      {:ok, _view, html} = conn |> log_in_user(regular) |> live(~p"/")
      refute html =~ ~s(href="/admin/oban")
    end
  end

  describe "ObanWebResolver" do
    test "resolves only %{id, email} from current_scope and grants :all only to admin emails" do
      Application.put_env(:zaimu_tomo, :admin_emails, ["operator@example.com"])

      admin = user_fixture(%{email: "operator@example.com"}) |> set_password()
      regular = user_fixture(%{email: "regular@example.com"})

      resolved =
        ObanWebResolver.resolve_user(%{assigns: %{current_scope: Scope.for_user(admin)}})

      assert resolved == %{id: admin.id, email: admin.email}
      refute Map.has_key?(resolved, :hashed_password)
      assert ObanWebResolver.resolve_user(%{assigns: %{}}) == nil

      assert ObanWebResolver.resolve_access(resolved) == :all

      assert ObanWebResolver.resolve_access(%{id: regular.id, email: regular.email}) ==
               {:forbidden, "/"}

      assert ObanWebResolver.resolve_access(nil) == {:forbidden, "/"}
    end
  end
end
