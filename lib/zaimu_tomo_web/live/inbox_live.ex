defmodule ZaimuTomoWeb.InboxLive do
  @moduledoc """
  The inbox's entry point. Opens the first document that needs the user on
  its invoice page, with the review queue beside it, or says that nothing
  does.
  """
  use ZaimuTomoWeb, :live_view

  alias ZaimuTomo.Review

  @impl true
  def mount(_params, _session, socket) do
    case Review.list_inbox(socket.assigns.current_scope) do
      [first | _] ->
        {:ok, push_navigate(socket, to: ~p"/documents/#{first.document}?from=inbox")}

      [] ->
        {:ok, assign(socket, page_title: "Inbox", current_path: "/inbox")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <h1 class="view-title">Inbox</h1>
    <p class="view-sub">Documents to check, book, or retry, one after another</p>

    <div class="card">
      <div class="empty-state inbox-done" id="inbox-empty">
        <img
          src={~p"/images/zaimutomo-logo-tanuki-mascot.png"}
          alt="The ZaimuTomo tanuki"
          width="160"
          height="160"
        />
        <div class="h">All caught up. Good job!</div>
        <div class="muted">
          Every document is checked and booked, so your books are up to date.
        </div>
        <div class="muted">
          New uploads land here once they're read. Upload one from
          <.link navigate={~p"/documents"}>Documents</.link>
          or look through the <.link navigate={~p"/journal_entries"}>journal</.link>.
        </div>
      </div>
    </div>
    """
  end
end
