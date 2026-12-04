defmodule ZaimuTomo.Documents do
  @moduledoc """
  The Documents context.
  """

  import Ecto.Query, warn: false

  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentIntelligence.Briefs
  alias ZaimuTomo.DocumentProcessing
  alias ZaimuTomo.DocumentProcessing.ExtractedContent.ExtractedContent
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Matters
  alias ZaimuTomo.Repo
  alias ZaimuTomo.Storage

  @doc """
  Subscribes to scoped notifications about any document changes.

  The broadcasted messages match the pattern:

    * {:created, %Document{}}
    * {:updated, %Document{}}
    * {:deleted, %Document{}}

  """
  def subscribe_documents(%Scope{} = scope) do
    Phoenix.PubSub.subscribe(ZaimuTomo.PubSub, documents_topic(scope))
  end

  defp broadcast_document(%Scope{} = scope, message) do
    Phoenix.PubSub.broadcast(ZaimuTomo.PubSub, documents_topic(scope), message)
  end

  defp documents_topic(%Scope{} = scope), do: "user:#{scope.user.id}:documents"

  @doc """
  Returns the list of documents.

  ## Examples

      iex> list_documents(scope)
      [%Document{}, ...]

  """
  def list_documents(%Scope{} = scope) do
    ec_query =
      from ec in ExtractedContent,
        order_by: [desc: ec.inserted_at, desc: ec.id],
        preload: [review_decision: :journal_entry]

    from(d in Document,
      where: d.user_id == ^scope.user.id,
      order_by: [desc: d.inserted_at],
      preload: [extracted_content: ^ec_query]
    )
    |> Repo.all()
  end

  @doc """
  Returns every persisted document object key in a stable order.

  This is intentionally unscoped because storage maintenance commands verify
  the complete document collection.
  """
  def list_document_object_keys do
    from(d in Document,
      order_by: [asc: d.id],
      select: d.object_key
    )
    |> Repo.all()
  end

  @doc """
  Gets a single document.

  Raises `Ecto.NoResultsError` if the Document does not exist.

  ## Examples

      iex> get_document!(scope, 123)
      %Document{}

      iex> get_document!(scope, 456)
      ** (Ecto.NoResultsError)

  """
  def get_document!(%Scope{} = scope, id) do
    Repo.get_by!(Document, id: id, user_id: scope.user.id)
  end

  @doc """
  Fetches a document within the authenticated scope.

  Returns `{:error, :not_found}` when the document does not exist or belongs to
  another user, so callers can treat inaccessible documents as missing.

  ## Examples

      iex> fetch_document(scope, "123")
      {:ok, %Document{}}

      iex> fetch_document(scope, "999")
      {:error, :not_found}

  """
  def fetch_document(%Scope{} = scope, id) do
    case Repo.get_by(Document, id: id, user_id: scope.user.id) do
      nil -> {:error, :not_found}
      document -> {:ok, document}
    end
  end

  def get_document_with_content!(%Scope{} = scope, id) do
    ec_query =
      from ec in ExtractedContent,
        order_by: [desc: ec.inserted_at, desc: ec.id],
        preload: [review_decision: :journal_entry]

    Document
    |> Repo.get_by!(id: id, user_id: scope.user.id)
    |> Repo.preload(extracted_content: ec_query)
  end

  @doc """
  Creates a document.

  ## Examples

      iex> create_document(scope, %{field: value})
      {:ok, %Document{}}

      iex> create_document(scope, %{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def create_document(%Scope{} = scope, attrs) do
    Ecto.Multi.new()
    |> Ecto.Multi.insert(:document, Document.changeset(%Document{}, attrs, scope))
    |> Oban.insert(:ocr_job, fn %{document: document} ->
      DocumentProcessing.ocr_job(document, scope.user.base_currency, nil)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{document: document}} ->
        broadcast_document(scope, {:created, document})
        {:ok, document}

      {:error, :document, changeset, _changes} ->
        {:error, changeset}

      # Should not happen: the job insert runs in the same transaction and its
      # failure rolls back the document. Mapped to a changeset so upload callers
      # still clean up the stored object on any insert failure.
      {:error, :ocr_job, changeset, _changes} ->
        {:error, changeset}
    end
  end

  @doc """
  Updates a document.

  ## Examples

      iex> update_document(scope, document, %{field: new_value})
      {:ok, %Document{}}

      iex> update_document(scope, document, %{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def update_document(%Scope{} = scope, %Document{} = document, attrs) do
    true = document.user_id == scope.user.id

    with {:ok, document = %Document{}} <-
           document
           |> Document.changeset(attrs, scope)
           |> Repo.update() do
      broadcast_document(scope, {:updated, document})
      {:ok, document}
    end
  end

  @doc """
  Deletes a document.

  ## Examples

      iex> delete_document(scope, document)
      {:ok, %Document{}}

      iex> delete_document(scope, document)
      {:error, %Ecto.Changeset{}}

  """
  def delete_document(%Scope{} = scope, %Document{} = document) do
    true = document.user_id == scope.user.id
    related_doc_ids = related_document_ids_for_invalidation(scope, document.id)

    document
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.foreign_key_constraint(:id,
      name: :journal_entries_review_decision_id_fkey,
      message: "has a posted journal entry and cannot be deleted"
    )
    |> Repo.delete()
    |> case do
      {:ok, document} ->
        Briefs.invalidate_briefs_referencing_document(scope, document.id)
        Briefs.mark_stale_for_documents(related_doc_ids)
        _ = Storage.delete_object(document.object_key)
        broadcast_document(scope, {:deleted, document})
        {:ok, document}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  defp related_document_ids_for_invalidation(scope, document_id) do
    rel_doc_ids =
      scope
      |> Matters.list_relationships_for_document(document_id)
      |> Enum.map(fn rel ->
        if rel.source_document_id == document_id,
          do: rel.target_document_id,
          else: rel.source_document_id
      end)

    matter_doc_ids =
      scope
      |> Matters.list_matters_for_document(document_id)
      |> Enum.flat_map(&Matters.confirmed_document_ids_in_matter(scope, &1.matter.id))

    (rel_doc_ids ++ matter_doc_ids)
    |> Enum.reject(&(&1 == document_id))
    |> Enum.uniq()
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking document changes.

  ## Examples

      iex> change_document(scope, document)
      %Ecto.Changeset{data: %Document{}}

  """
  def change_document(%Scope{} = scope, %Document{} = document, attrs \\ %{}) do
    true = document.user_id == scope.user.id

    Document.changeset(document, attrs, scope)
  end
end
