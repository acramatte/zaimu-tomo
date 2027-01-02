defmodule ZaimuTomoWeb.NotificationLive do
  use ZaimuTomoWeb, :live_view

  alias ZaimuTomo.Documents
  alias ZaimuTomo.Notifications
  alias ZaimuTomoWeb.UserAuth

  on_mount {UserAuth, :require_authenticated}
  @page_size 10

  @impl true
  def mount(_, _, socket) do
    scope = socket.assigns.current_scope

    if connected?(socket) do
      Notifications.subscribe(scope)
      Documents.subscribe_documents(scope)
    end

    {:ok,
     socket
     |> assign(
       admin: UserAuth.admin_user?(scope.user),
       panel: :closed,
       unread: false,
       limit: @page_size,
       alert: nil,
       error: false
     )
     |> refresh()}
  end

  @impl true
  def handle_info({:notifications, event}, socket) do
    socket = refresh(socket)

    if event in [:failure, :news, :reminder] and socket.assigns.panel == :closed do
      ref = make_ref()
      Process.send_after(self(), {:dismiss, ref}, 6000)
      {:noreply, assign(socket, alert: event, timer: ref)}
    else
      {:noreply, assign(socket, alert: nil)}
    end
  end

  def handle_info({:dismiss, ref}, %{assigns: %{timer: ref}} = socket),
    do: {:noreply, assign(socket, alert: nil)}

  def handle_info({:deleted, _}, socket), do: {:noreply, refresh(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("toggle", _, socket) do
    panel = if socket.assigns.panel == :closed, do: :inbox, else: :closed

    {:noreply,
     socket |> assign(panel: panel, unread: false, limit: @page_size, alert: nil) |> refresh()}
  end

  def handle_event("close", _, socket), do: {:noreply, assign(socket, panel: :closed)}

  def handle_event("filter", %{"filter" => filter}, socket) do
    {:noreply, socket |> assign(unread: filter == "unread", limit: @page_size) |> refresh()}
  end

  def handle_event("more", _, socket),
    do: {:noreply, socket |> update(:limit, &(&1 + @page_size)) |> refresh()}

  def handle_event("read", %{"id" => "all"}, socket) do
    Notifications.mark_read(socket.assigns.current_scope, :all)
    {:noreply, socket}
  end

  def handle_event(action, %{"id" => id}, socket) when action in ["read", "open"] do
    note = Enum.find(socket.assigns.notes, &(to_string(&1.id) == id))
    if note, do: Notifications.mark_read(socket.assigns.current_scope, note.id)

    case {action, note} do
      {"open", %{review_year: year}} when is_integer(year) ->
        {:noreply, redirect(socket, to: ~p"/year-in-review?year=#{year}")}

      {"open", %{document_id: id}} when is_integer(id) ->
        {:noreply, push_navigate(socket, to: ~p"/documents/#{id}")}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("compose", _, %{assigns: %{admin: true}} = socket),
    do: {:noreply, assign(socket, panel: :compose, error: false)}

  def handle_event("cancel", _, socket),
    do: {:noreply, socket |> assign(panel: :inbox) |> refresh()}

  def handle_event("publish", attrs, %{assigns: %{panel: :compose, admin: true}} = socket) do
    case Notifications.announce(attrs) do
      :ok -> {:noreply, socket |> assign(panel: :inbox, unread: false) |> refresh()}
      {:error, _} -> {:noreply, assign(socket, error: true)}
    end
  end

  def handle_event(event, _, socket) when event in ["compose", "publish"], do: {:noreply, socket}

  defp refresh(socket) do
    %{current_scope: scope, panel: panel, unread: unread, limit: limit} = socket.assigns
    socket = assign(socket, count: Notifications.unread_count(scope))

    if panel == :inbox do
      {notes, rest} = Notifications.list(scope, unread, limit + 1) |> Enum.split(limit)
      assign(socket, notes: notes, more: rest != [])
    else
      socket
    end
  end

  defp icon_name(:failure), do: "hero-document-minus"
  defp icon_name(:news), do: "hero-megaphone"
  defp icon_name(:reminder), do: "hero-clock"

  defp label(:failure), do: "Invoice processing failed"
  defp label(:news), do: "New announcement"
  defp label(:reminder), do: "New reminder"
end
