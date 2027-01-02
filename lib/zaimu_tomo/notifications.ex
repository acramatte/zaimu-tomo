defmodule ZaimuTomo.Notifications do
  @moduledoc "Per-user inbox for invoice failures, announcements and reminders."
  import Ecto.Query

  alias ZaimuTomo.Accounting.JournalEntry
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

  defp pending_reviews(year) do
    from e in JournalEntry,
      left_join: n in Notification,
      on: n.user_id == e.user_id and n.review_year == ^year,
      where: e.status == "posted" and e.amount_cents > 0 and is_nil(n.id),
      where: e.date >= ^Date.new!(year, 1, 1) and e.date < ^Date.new!(year + 1, 1, 1),
      distinct: true,
      select: e.user_id
  end

  def review_delivery(year) do
    %{
      year: year,
      pending: Repo.aggregate(pending_reviews(year), :count),
      sent: Repo.aggregate(from(n in Notification, where: n.review_year == ^year), :count)
    }
  end

  @doc "Send to eligible users after the caller checks admin access and the completed year."
  def send_review_invitations(year) do
    invitation =
      from id in subquery(pending_reviews(year)),
        select: %{
          user_id: id.user_id,
          kind: "news",
          review_year: ^year,
          title: ^"Your #{year} Year in Review is ready",
          body: "Look back at your spending and highlights.",
          inserted_at: ^DateTime.utc_now(:second)
        }

    {count, rows} =
      Repo.insert_all(Notification, invitation, on_conflict: :nothing, returning: [:user_id])

    Enum.each(rows, &changed(&1.user_id, :news))
    count
  end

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
