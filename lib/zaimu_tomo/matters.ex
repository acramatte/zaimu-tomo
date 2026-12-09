defmodule ZaimuTomo.Matters do
  @moduledoc """
  Scoped context for user-owned financial matters, matter-document links,
  direct document relationships, and matter timelines.

  Every public operation accepts `%ZaimuTomo.Accounts.Scope{}` first and
  verifies ownership on both sides of any link or relationship. Foreign IDs
  behave as missing (`{:error, :not_found}` or `Ecto.NoResultsError`).
  """

  import Ecto.Query, warn: false

  alias ZaimuTomo.Accounts.Scope
  alias ZaimuTomo.DocumentIntelligence
  alias ZaimuTomo.DocumentIntelligence.Briefs
  alias ZaimuTomo.DocumentIntelligence.DocumentInterpretation
  alias ZaimuTomo.DocumentProcessing.ExtractedContent.ExtractedContent
  alias ZaimuTomo.Documents
  alias ZaimuTomo.Documents.Document
  alias ZaimuTomo.Matters.DocumentRelationship
  alias ZaimuTomo.Matters.FinancialMatter
  alias ZaimuTomo.Matters.MatterDocument
  alias ZaimuTomo.Repo
  alias ZaimuTomo.Review.ReviewDecision

  # ---------------------------------------------------------------------------
  # Financial matters CRUD
  # ---------------------------------------------------------------------------

  @doc "Lists the scope user's matters, newest updated first. Optional `status:` filter."
  @spec list_matters(Scope.t(), keyword()) :: [FinancialMatter.t()]
  def list_matters(%Scope{user: %{id: user_id}}, opts \\ []) do
    status = Keyword.get(opts, :status)

    base =
      from(m in FinancialMatter,
        where: m.user_id == ^user_id,
        order_by: [desc: m.updated_at, desc: m.id],
        preload: [:matter_documents]
      )

    base =
      if status in FinancialMatter.statuses(),
        do: where(base, [m], m.status == ^status),
        else: base

    Repo.all(base)
  end

  @doc """
  Searches matters owned by `scope.user` (excluding `exclude_matter_ids`) by
  substring match on `title`, `issuer`, or `subject_label`. Returns `[]` for
  blank queries.
  """
  @spec search_linkable_matters(Scope.t(), [integer()], String.t(), pos_integer()) ::
          [FinancialMatter.t()]
  def search_linkable_matters(
        %Scope{user: %{id: user_id}},
        exclude_matter_ids,
        query,
        limit \\ 5
      )
      when is_list(exclude_matter_ids) and is_binary(query) and is_integer(limit) do
    case String.trim(query) do
      "" ->
        []

      trimmed ->
        pattern = "%" <> escape_ilike(trimmed) <> "%"

        base =
          from(m in FinancialMatter,
            where:
              m.user_id == ^user_id and
                (ilike(m.title, ^pattern) or
                   ilike(m.issuer, ^pattern) or
                   ilike(m.subject_label, ^pattern)),
            order_by: [desc: m.updated_at, desc: m.id],
            limit: ^limit
          )

        base =
          if exclude_matter_ids == [],
            do: base,
            else: where(base, [m], m.id not in ^exclude_matter_ids)

        Repo.all(base)
    end
  end

  defp escape_ilike(term), do: String.replace(term, ~r/([%_\\])/, "\\\\\\1")

  @doc "Fetches a single matter owned by `scope.user`."
  @spec fetch_matter(Scope.t(), integer() | String.t()) ::
          {:ok, FinancialMatter.t()} | {:error, :not_found}
  def fetch_matter(%Scope{user: %{id: user_id}}, id) do
    case Repo.get_by(FinancialMatter, id: id, user_id: user_id) do
      %FinancialMatter{} = matter -> {:ok, matter}
      nil -> {:error, :not_found}
    end
  end

  @doc "Gets a single matter owned by `scope.user`, raising `Ecto.NoResultsError` if missing."
  @spec get_matter!(Scope.t(), integer() | String.t()) :: FinancialMatter.t()
  def get_matter!(%Scope{user: %{id: user_id}}, id) do
    Repo.get_by!(FinancialMatter, id: id, user_id: user_id)
  end

  @doc "Creates a user-owned matter (always starting in `open` status)."
  @spec create_matter(Scope.t(), map()) ::
          {:ok, FinancialMatter.t()} | {:error, Ecto.Changeset.t()}
  def create_matter(%Scope{user: %{id: user_id}}, attrs) when is_map(attrs) do
    attrs = attrs |> stringify_keys() |> Map.put("user_id", user_id)

    %FinancialMatter{}
    |> FinancialMatter.create_matter_changeset(attrs)
    |> Repo.insert()
  end

  @doc "Updates a matter owned by `scope.user`."
  @spec update_matter(Scope.t(), FinancialMatter.t(), map()) ::
          {:ok, FinancialMatter.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update_matter(
        %Scope{user: %{id: user_id}},
        %FinancialMatter{user_id: user_id} = matter,
        attrs
      )
      when is_map(attrs) do
    matter
    |> FinancialMatter.update_matter_changeset(stringify_keys(attrs))
    |> Repo.update()
  end

  def update_matter(%Scope{}, %FinancialMatter{}, _attrs), do: {:error, :not_found}

  @doc "Deletes a matter owned by `scope.user`, marking previously linked documents' briefs stale."
  @spec delete_matter(Scope.t(), FinancialMatter.t()) ::
          {:ok, FinancialMatter.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def delete_matter(%Scope{user: %{id: user_id}}, %FinancialMatter{user_id: user_id} = matter) do
    doc_ids =
      from(md in MatterDocument,
        where: md.matter_id == ^matter.id and md.user_id == ^user_id,
        select: md.document_id
      )
      |> Repo.all()

    with {:ok, deleted} <- Repo.delete(matter) do
      invalidate_and_enqueue_briefs(user_id, doc_ids)
      {:ok, deleted}
    end
  end

  def delete_matter(%Scope{}, %FinancialMatter{}), do: {:error, :not_found}

  @doc "Returns a changeset for tracking matter form changes."
  @spec change_matter(Scope.t(), FinancialMatter.t(), map()) :: Ecto.Changeset.t()
  def change_matter(%Scope{user: %{id: user_id}}, %FinancialMatter{id: nil} = matter, attrs) do
    attrs = attrs |> stringify_keys() |> Map.put("user_id", user_id)
    FinancialMatter.create_matter_changeset(matter, attrs)
  end

  def change_matter(%Scope{}, %FinancialMatter{} = matter, attrs) do
    FinancialMatter.update_matter_changeset(matter, stringify_keys(attrs))
  end

  def change_matter(%Scope{} = scope, %FinancialMatter{} = matter) do
    change_matter(scope, matter, %{})
  end

  # ---------------------------------------------------------------------------
  # Matter <-> Document links
  # ---------------------------------------------------------------------------

  @doc """
  Links an owned document to an owned matter as a user-confirmed link.

  If a suggestion or rejected link already exists for `(matter_id, document_id)`,
  promotes it to a user-confirmed link.
  """
  @spec link_document(Scope.t(), integer(), integer(), map()) ::
          {:ok, MatterDocument.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def link_document(%Scope{user: %{id: user_id}} = scope, matter_id, document_id, attrs \\ %{}) do
    with {:ok, matter} <- fetch_matter(scope, matter_id),
         {:ok, document} <- Documents.fetch_document(scope, document_id) do
      role = resolve_link_role(scope, document.id, attrs)
      now = DateTime.utc_now(:second)

      link_attrs = %{
        matter_id: matter.id,
        document_id: document.id,
        user_id: user_id,
        role: role,
        link_source: "user",
        rationale: Map.get(attrs, :rationale) || Map.get(attrs, "rationale"),
        confirmed_at: now,
        rejected_at: nil
      }

      result =
        case Repo.get_by(MatterDocument, matter_id: matter.id, document_id: document.id) do
          nil -> %MatterDocument{} |> MatterDocument.changeset(link_attrs) |> Repo.insert()
          existing -> existing |> MatterDocument.changeset(link_attrs) |> Repo.update()
        end

      with {:ok, link} <- result do
        mark_matter_briefs_stale_and_enqueue(scope, matter.id, [document.id])
        {:ok, link}
      end
    end
  end

  @doc """
  Creates a system suggestion linking a document to a matter unless a confirmed,
  suggested, or rejected link already exists for that pair.
  """
  @spec suggest_matter_document(Scope.t(), integer(), integer(), map()) ::
          {:ok, MatterDocument.t()} | {:skip, :already_decided} | {:error, term()}
  def suggest_matter_document(
        %Scope{user: %{id: user_id}} = scope,
        matter_id,
        document_id,
        attrs \\ %{}
      ) do
    with {:ok, matter} <- fetch_matter(scope, matter_id),
         {:ok, document} <- Documents.fetch_document(scope, document_id) do
      case Repo.get_by(MatterDocument, matter_id: matter.id, document_id: document.id) do
        %MatterDocument{} ->
          {:skip, :already_decided}

        nil ->
          role = resolve_link_role(scope, document.id, attrs)

          %MatterDocument{}
          |> MatterDocument.changeset(%{
            matter_id: matter.id,
            document_id: document.id,
            user_id: user_id,
            role: role,
            link_source: "system_suggestion",
            confidence: Map.get(attrs, :confidence) || Map.get(attrs, "confidence"),
            rationale: Map.get(attrs, :rationale) || Map.get(attrs, "rationale"),
            confirmed_at: nil,
            rejected_at: nil
          })
          |> Repo.insert()
      end
    end
  end

  @doc "Confirms a suggested matter-document link."
  @spec confirm_matter_document(Scope.t(), integer()) ::
          {:ok, MatterDocument.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def confirm_matter_document(%Scope{user: %{id: user_id}} = scope, matter_document_id) do
    case Repo.get_by(MatterDocument, id: matter_document_id, user_id: user_id) do
      nil ->
        {:error, :not_found}

      %MatterDocument{} = link ->
        with {:ok, updated} <-
               link
               |> MatterDocument.changeset(%{
                 confirmed_at: DateTime.utc_now(:second),
                 rejected_at: nil
               })
               |> Repo.update() do
          mark_matter_briefs_stale_and_enqueue(scope, updated.matter_id, [updated.document_id])
          {:ok, updated}
        end
    end
  end

  @doc "Rejects a suggested matter-document link (kept for audit, excluded from retrieval)."
  @spec reject_matter_document(Scope.t(), integer()) ::
          {:ok, MatterDocument.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def reject_matter_document(%Scope{user: %{id: user_id}} = scope, matter_document_id) do
    case Repo.get_by(MatterDocument, id: matter_document_id, user_id: user_id) do
      nil ->
        {:error, :not_found}

      %MatterDocument{} = link ->
        with {:ok, updated} <-
               link
               |> MatterDocument.changeset(%{
                 confirmed_at: nil,
                 rejected_at: DateTime.utc_now(:second)
               })
               |> Repo.update() do
          mark_matter_briefs_stale_and_enqueue(scope, updated.matter_id, [updated.document_id])
          {:ok, updated}
        end
    end
  end

  @doc "Unlinks a document from a matter without modifying source document or review facts."
  @spec unlink_document(Scope.t(), integer(), integer()) ::
          {:ok, MatterDocument.t()} | {:error, :not_found}
  def unlink_document(%Scope{user: %{id: user_id}} = scope, matter_id, document_id) do
    case Repo.get_by(MatterDocument,
           matter_id: matter_id,
           document_id: document_id,
           user_id: user_id
         ) do
      nil ->
        {:error, :not_found}

      %MatterDocument{} = link ->
        with {:ok, deleted} <- Repo.delete(link) do
          mark_matter_briefs_stale_and_enqueue(scope, matter_id, [document_id])
          {:ok, deleted}
        end
    end
  end

  @doc "Lists non-rejected matters linked (confirmed or suggested) to `document_id`."
  @spec list_matters_for_document(Scope.t(), integer()) :: [
          %{
            matter: FinancialMatter.t(),
            link: MatterDocument.t(),
            link_state: :confirmed | :suggested
          }
        ]
  def list_matters_for_document(%Scope{user: %{id: user_id}}, document_id) do
    from(md in MatterDocument,
      join: m in FinancialMatter,
      on: m.id == md.matter_id,
      where:
        md.user_id == ^user_id and
          m.user_id == ^user_id and
          md.document_id == ^document_id and
          is_nil(md.rejected_at),
      order_by: [desc_nulls_last: md.confirmed_at, desc: md.inserted_at],
      preload: [matter: m]
    )
    |> Repo.all()
    |> Enum.map(fn link ->
      %{matter: link.matter, link: link, link_state: MatterDocument.state(link)}
    end)
  end

  @doc "Returns confirmed document IDs belonging to `matter_id` for `scope.user`."
  @spec confirmed_document_ids_in_matter(Scope.t(), integer()) :: [integer()]
  def confirmed_document_ids_in_matter(%Scope{user: %{id: user_id}}, matter_id) do
    from(md in MatterDocument,
      where:
        md.user_id == ^user_id and
          md.matter_id == ^matter_id and
          not is_nil(md.confirmed_at) and
          is_nil(md.rejected_at),
      select: md.document_id
    )
    |> Repo.all()
  end

  @doc """
  Returns the chronologically ordered timeline for a matter.

  Each entry includes:

    * `:link` — `%MatterDocument{}`
    * `:link_state` — `:confirmed` | `:suggested`
    * `:document` — `%Document{}`
    * `:interpretation` — effective `%DocumentInterpretation{}` or `nil`
    * `:timeline_date` — `%Date{}` used for ordering
    * `:ordering_basis` — `:document_date` | `:upload_date`
  """
  @spec matter_timeline(Scope.t(), integer()) :: [map()]
  def matter_timeline(%Scope{user: %{id: user_id}} = scope, matter_id) do
    links =
      from(md in MatterDocument,
        join: d in Document,
        on: d.id == md.document_id,
        where:
          md.user_id == ^user_id and
            d.user_id == ^user_id and
            md.matter_id == ^matter_id and
            is_nil(md.rejected_at),
        preload: [document: d]
      )
      |> Repo.all()

    doc_ids = Enum.map(links, & &1.document_id)
    invoice_dates = load_invoice_dates(user_id, doc_ids)

    links
    |> Enum.map(fn link ->
      %{effective: interp} =
        DocumentIntelligence.get_effective_interpretation(scope, link.document_id)

      {date, basis} =
        resolve_timeline_date(interp, Map.get(invoice_dates, link.document_id), link.document)

      %{
        link: link,
        link_state: MatterDocument.state(link),
        document: link.document,
        interpretation: interp,
        timeline_date: date,
        ordering_basis: basis
      }
    end)
    |> Enum.sort_by(
      fn entry -> {entry.timeline_date, entry.document.inserted_at, entry.document.id} end,
      &timeline_precedes?/2
    )
  end

  defp timeline_precedes?({d1, t1, id1}, {d2, t2, id2}) do
    case Date.compare(d1, d2) do
      :lt -> true
      :gt -> false
      :eq -> timestamp_or_id_precedes?(t1, id1, t2, id2)
    end
  end

  defp timestamp_or_id_precedes?(t1, id1, t2, id2) do
    case DateTime.compare(t1, t2) do
      :lt -> true
      :gt -> false
      :eq -> id1 <= id2
    end
  end

  defp resolve_timeline_date(%DocumentInterpretation{document_date: %Date{} = d}, _inv, _doc),
    do: {d, :document_date}

  defp resolve_timeline_date(_interp, %Date{} = inv_date, _doc),
    do: {inv_date, :document_date}

  defp resolve_timeline_date(_interp, _inv, %Document{inserted_at: inserted_at}) do
    {DateTime.to_date(inserted_at), :upload_date}
  end

  defp load_invoice_dates(_user_id, []), do: %{}

  defp load_invoice_dates(user_id, doc_ids) do
    from(ec in ExtractedContent,
      where: ec.user_id == ^user_id and ec.document_id in ^doc_ids and ec.status == "success",
      distinct: ec.document_id,
      order_by: [asc: ec.document_id, desc: ec.inserted_at, desc: ec.id],
      preload: [:review_decision]
    )
    |> Repo.all()
    |> Map.new(fn ec ->
      data =
        case ec.review_decision do
          %ReviewDecision{} = rd -> ReviewDecision.effective_data(rd)
          _ -> ec.extracted_data
        end

      parsed =
        with %{invoice_date: date_str} when is_binary(date_str) <- data,
             {:ok, date} <- Date.from_iso8601(date_str) do
          date
        else
          _ -> nil
        end

      {ec.document_id, parsed}
    end)
  end

  # ---------------------------------------------------------------------------
  # Direct document relationships
  # ---------------------------------------------------------------------------

  @doc """
  Lists active (`confirmed` and `suggested`) direct relationships where
  `document_id` is either source or target, scoped to `scope.user`.
  """
  @spec list_relationships_for_document(Scope.t(), integer()) :: [DocumentRelationship.t()]
  def list_relationships_for_document(%Scope{user: %{id: user_id}}, document_id) do
    from(r in DocumentRelationship,
      where:
        r.user_id == ^user_id and
          (r.source_document_id == ^document_id or r.target_document_id == ^document_id) and
          r.status in ["confirmed", "suggested"],
      order_by: [
        asc: fragment("CASE WHEN ? = 'confirmed' THEN 0 ELSE 1 END", r.status),
        desc: r.inserted_at
      ],
      preload: [:source_document, :target_document]
    )
    |> Repo.all()
  end

  @doc """
  Creates a user-confirmed direct relationship between two documents owned by
  `scope.user`.
  """
  @spec create_relationship(Scope.t(), map()) ::
          {:ok, DocumentRelationship.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def create_relationship(%Scope{user: %{id: user_id}} = scope, attrs) when is_map(attrs) do
    attrs = stringify_keys(attrs)
    source_id = parse_int(attrs["source_document_id"])
    target_id = parse_int(attrs["target_document_id"])

    with {:ok, _source} <- fetch_scoped_doc(scope, source_id),
         {:ok, _target} <- fetch_scoped_doc(scope, target_id) do
      rel_attrs =
        Map.merge(attrs, %{
          "source_document_id" => source_id,
          "target_document_id" => target_id,
          "user_id" => user_id,
          "evidence" => Map.get(attrs, "evidence") || %{"signal" => "user_manual"}
        })

      with {:ok, rel} <-
             rel_attrs |> DocumentRelationship.user_relationship_changeset() |> Repo.insert() do
        invalidate_and_enqueue_briefs(user_id, [source_id, target_id])
        {:ok, Repo.preload(rel, [:source_document, :target_document])}
      end
    end
  end

  @doc """
  Records a machine-suggested relationship between two scoped documents.

  Respects prior user decisions across BOTH directions `{A, B}` and `{B, A}`:

    * If an active (`suggested` or `confirmed`) relationship already exists
      between the pair for `relationship_type` in either direction, returns
      `{:skip, :already_active}`.
    * If a `rejected` relationship exists between the pair (in either direction)
      with the same content-derived `evidence_fingerprint`, returns
      `{:skip, :rejected}`.
  """
  @spec suggest_relationship(Scope.t(), map()) ::
          {:ok, DocumentRelationship.t()}
          | {:skip, :already_active | :rejected}
          | {:error, :not_found | Ecto.Changeset.t()}
  def suggest_relationship(%Scope{user: %{id: user_id}} = scope, attrs) when is_map(attrs) do
    attrs = stringify_keys(attrs)
    source_id = parse_int(attrs["source_document_id"])
    target_id = parse_int(attrs["target_document_id"])
    rel_type = attrs["relationship_type"]
    evidence = Map.get(attrs, "evidence") || %{}
    fingerprint = DocumentRelationship.fingerprint_evidence(evidence)

    with {:ok, _source} <- fetch_scoped_doc(scope, source_id),
         {:ok, _target} <- fetch_scoped_doc(scope, target_id) do
      existing = existing_relationships_for_pair(user_id, source_id, target_id, rel_type)

      insert_suggestion_if_allowed(existing, fingerprint, attrs, %{
        source_id: source_id,
        target_id: target_id,
        user_id: user_id,
        evidence: evidence
      })
    end
  end

  defp existing_relationships_for_pair(user_id, source_id, target_id, rel_type) do
    from(r in DocumentRelationship,
      where:
        r.user_id == ^user_id and
          ((r.source_document_id == ^source_id and r.target_document_id == ^target_id) or
             (r.source_document_id == ^target_id and r.target_document_id == ^source_id)) and
          r.relationship_type == ^rel_type
    )
    |> Repo.all()
  end

  defp insert_suggestion_if_allowed(existing, fingerprint, attrs, ctx) do
    cond do
      Enum.any?(existing, &(&1.status in ["suggested", "confirmed"])) ->
        {:skip, :already_active}

      rejected_for_evidence?(existing, fingerprint) ->
        {:skip, :rejected}

      true ->
        attrs
        |> Map.merge(%{
          "source_document_id" => ctx.source_id,
          "target_document_id" => ctx.target_id,
          "user_id" => ctx.user_id,
          "evidence" => ctx.evidence,
          "evidence_fingerprint" => fingerprint
        })
        |> DocumentRelationship.machine_relationship_changeset()
        |> Repo.insert()
    end
  end

  defp rejected_for_evidence?(existing, fingerprint) do
    Enum.any?(existing, fn r ->
      r.status == "rejected" and
        (r.evidence_fingerprint == fingerprint or is_nil(r.evidence_fingerprint))
    end)
  end

  @doc "Confirms a suggested relationship owned by `scope.user`, marking both documents' briefs stale."
  @spec confirm_relationship(Scope.t(), integer()) ::
          {:ok, DocumentRelationship.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def confirm_relationship(%Scope{user: %{id: user_id}}, relationship_id) do
    case Repo.get_by(DocumentRelationship, id: relationship_id, user_id: user_id) do
      nil ->
        {:error, :not_found}

      %DocumentRelationship{} = rel ->
        with {:ok, updated} <-
               rel
               |> DocumentRelationship.decide_relationship_changeset(:confirm)
               |> Repo.update() do
          invalidate_and_enqueue_briefs(user_id, [
            updated.source_document_id,
            updated.target_document_id
          ])

          {:ok, Repo.preload(updated, [:source_document, :target_document])}
        end
    end
  end

  @doc "Rejects a relationship owned by `scope.user`, retaining it so the same suggestion does not return."
  @spec reject_relationship(Scope.t(), integer()) ::
          {:ok, DocumentRelationship.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def reject_relationship(%Scope{user: %{id: user_id}}, relationship_id) do
    case Repo.get_by(DocumentRelationship, id: relationship_id, user_id: user_id) do
      nil ->
        {:error, :not_found}

      %DocumentRelationship{} = rel ->
        with {:ok, updated} <-
               rel
               |> DocumentRelationship.decide_relationship_changeset(:reject)
               |> Repo.update() do
          invalidate_and_enqueue_briefs(user_id, [
            updated.source_document_id,
            updated.target_document_id
          ])

          {:ok, updated}
        end
    end
  end

  defp mark_matter_briefs_stale_and_enqueue(%Scope{user: %{id: user_id}} = scope, matter_id, ids) do
    all_ids = confirmed_document_ids_in_matter(scope, matter_id) ++ ids
    invalidate_and_enqueue_briefs(user_id, all_ids)
  end

  defp invalidate_and_enqueue_briefs(user_id, doc_ids) do
    invalidated = Briefs.mark_stale_for_documents(doc_ids)

    Enum.each(invalidated, fn doc_id ->
      _ = DocumentIntelligence.enqueue_for_document(doc_id, user_id, skip_interpretation: true)
    end)

    :ok
  end

  defp fetch_scoped_doc(_scope, nil), do: {:error, :not_found}
  defp fetch_scoped_doc(scope, id), do: Documents.fetch_document(scope, id)

  defp resolve_link_role(scope, document_id, attrs) do
    explicit = Map.get(attrs, :role) || Map.get(attrs, "role")

    if explicit in DocumentInterpretation.document_roles() do
      explicit
    else
      case DocumentIntelligence.get_effective_interpretation(scope, document_id) do
        %{effective: %{document_role: role}} when is_binary(role) -> role
        _ -> "other"
      end
    end
  end

  defp stringify_keys(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp parse_int(val) when is_integer(val), do: val

  defp parse_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp parse_int(_), do: nil
end
