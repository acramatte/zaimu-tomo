defmodule ZaimuTomo.Notifications do
  @moduledoc "Per-user inbox for invoice failures, announcements and reminders."
  import Ecto.Query

  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.Accounts.User
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Notifications.Notification
  alias ZaimuTomo.Repo

  def subscribe(%Scope{user: user}) do
    Phoenix.PubSub.subscribe(ZaimuTomo.PubSub, topic(user.id))
  end

  defp topic(id), do: "notifications:#{id}"

  def changed(id, event) do
    Phoenix.PubSub.broadcast(ZaimuTomo.PubSub, topic(id), {:notifications, event})
  end

  defp inbox(%Scope{user: user}), do: from(n in Notification, where: n.user_id == ^user.id)

  def unread_count(scope), do: inbox(scope) |> where(read: false) |> Repo.aggregate(:count)

  def list(scope, unread_only, limit) do
    query = inbox(scope)
    query = if unread_only, do: where(query, read: false), else: query

    Repo.all(
      from n in query,
        order_by: [desc: n.id],
        limit: ^limit,
        left_join: d in assoc(n, :document),
        preload: [document: d]
    )
  end

  def mark_read(scope, target) do
    query = where(inbox(scope), read: false)
    query = if target == :all, do: query, else: where(query, id: ^target)
    {count, _} = Repo.update_all(query, set: [read: true])
    if count > 0, do: changed(scope.user.id, :read)
  end

  # Written under the same document lock as the terminal extraction.
  def record_failure(%Document{} = doc) do
    Repo.insert!(
      %Notification{
        user_id: doc.user_id,
        document_id: doc.id,
        kind: :failure,
        title: "Invoice processing failed"
      },
      on_conflict: :nothing,
      conflict_target: :document_id
    )
  end

  def clear_failure(%Document{} = doc) do
    Repo.delete_all(from n in Notification, where: n.document_id == ^doc.id)
  end

  def remind(%Scope{user: user}, attrs) do
    with {:ok, note} <-
           Notification.message(:reminder, attrs)
           |> Ecto.Changeset.put_change(:user_id, user.id)
           |> Repo.insert() do
      changed(user.id, :reminder)
      {:ok, note}
    end
  end

  @doc "Publish to current users after the caller checks admin access."
  def announce(attrs) do
    with {:ok, note} <- Ecto.Changeset.apply_action(Notification.message(:news, attrs), :insert) do
      now = DateTime.utc_now(:second)

      recipients =
        from u in User,
          select: %{
            user_id: u.id,
            kind: "news",
            title: ^note.title,
            body: ^note.body,
            inserted_at: ^now
          }

      {_, rows} = Repo.insert_all(Notification, recipients, returning: [:user_id])
      Enum.each(rows, &changed(&1.user_id, :news))
      :ok
    end
  end
end
