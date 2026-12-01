defmodule ZaimuTomoWeb.ObanWebResolver do
  @moduledoc """
  Authorization resolver for Oban Web (`/admin/oban`).

  Returns only a minimal `%{id, email}` map from `resolve_user/1` so sensitive
  fields on `%Accounts.User{}` (such as `hashed_password`) are never serialized
  into the signed LiveView `data-phx-session` attribute. Delegates access checks
  to `ZaimuTomoWeb.UserAuth.admin_email?/1` so Oban Web shares the same
  fail-closed `ADMIN_EMAILS` allowlist as LiveDashboard.
  """

  @behaviour Oban.Web.Resolver

  alias ZaimuTomo.Accounts.User
  alias ZaimuTomoWeb.UserAuth

  @impl true
  def resolve_user(conn) do
    case conn.assigns[:current_scope] do
      %{user: %User{id: id, email: email}} -> %{id: id, email: email}
      _ -> nil
    end
  end

  @impl true
  def resolve_access(%{email: email}) do
    if UserAuth.admin_email?(email) do
      :all
    else
      {:forbidden, "/"}
    end
  end

  def resolve_access(_user), do: {:forbidden, "/"}
end
