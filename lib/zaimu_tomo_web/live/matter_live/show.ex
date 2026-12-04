defmodule ZaimuTomoWeb.MatterLive.Show do
  @moduledoc """
  Authenticated matter detail page displaying the chronological document
  timeline, explicit ordering basis (`Document date` vs `Upload date`),
  confirmed vs suggested link badges, and manual link/confirmation controls.
  """

  use ZaimuTomoWeb, :live_view

  alias ZaimuTomo.DocumentIntelligence.DocumentInterpretation
  alias ZaimuTomo.Documents
  alias ZaimuTomo.Matters
  alias ZaimuTomo.Matters.FinancialMatter

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    scope = socket.assigns.current_scope
    matter = Matters.get_matter!(scope, id)

    {:ok,
     socket
     |> assign(:current_path, "/matters")
     |> assign(:editing?, false)
     |> load_matter(matter)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} shell={:product}>
      <div style="display:flex;align-items:center;gap:12px;margin-bottom:6px">
        <.link class="btn sm" navigate={~p"/matters"}>← Matters</.link>
        <span class="pill" id="matter-status-pill">{FinancialMatter.status_label(@matter.status)}</span>
        <span class="pill">{FinancialMatter.kind_label(@matter.kind)}</span>
      </div>

      <div class="view-title-row">
        <div>
          <h1 class="view-title">{@matter.title}</h1>
          <p class="view-sub">
            {matter_subtitle(@matter)}
          </p>
        </div>
        <div style="display:flex;gap:8px">
          <button type="button" class="btn sm" id="matter-edit-toggle" phx-click="toggle_edit">
            {if @editing?, do: "Close edit", else: "Edit"}
          </button>
          <button
            type="button"
            class="btn sm ghost danger-text"
            id="matter-delete"
            phx-click="delete_matter"
            data-confirm="Delete this matter? Source documents and journal entries remain untouched."
          >
            Delete
          </button>
        </div>
      </div>

      <section :if={@editing?} class="card" id="matter-edit-card" style="margin-top:16px">
        <div class="card-head">
          <div class="card-title">Edit matter</div>
        </div>
        <.form for={@form} id="matter-edit-form" phx-submit="update_matter">
          <div class="invoice-fields">
            <.input field={@form[:title]} label="Title" required />
            <div class="invoice-field-pair">
              <.input
                field={@form[:kind]}
                type="select"
                label="Kind"
                options={FinancialMatter.kind_options()}
              />
              <.input
                field={@form[:status]}
                type="select"
                label="Status"
                options={FinancialMatter.status_options()}
              />
            </div>
            <div class="invoice-field-pair">
              <.input field={@form[:issuer]} label="Issuer" />
              <.input field={@form[:subject_label]} label="Subject" />
            </div>
          </div>
          <p class="muted" style="font-size:12px;margin:8px 0 0">
            Matter status is descriptive only and never changes invoice reviews, journal entries, or tax claims.
          </p>
          <div class="invoice-actions" style="margin-top:12px">
            <button type="button" class="btn sm ghost" phx-click="toggle_edit">Cancel</button>
            <button type="submit" class="btn sm primary" phx-disable-with="Saving…">Save changes</button>
          </div>
        </.form>
      </section>

      <section class="card" id="matter-timeline" style="margin-top:20px">
        <div class="card-head">
          <div class="card-title">Document timeline</div>
          <div class="card-meta">
            {length(@timeline)} {if length(@timeline) == 1, do: "document", else: "documents"}
          </div>
        </div>

        <div :if={@timeline == []} class="empty-state" id="matter-timeline-empty">
          <div class="h">No documents linked yet</div>
          <div class="muted">
            Link an uploaded document below to build the chronology for this matter.
          </div>
        </div>

        <div
          :for={entry <- @timeline}
          class="matter-timeline-item"
          id={"timeline-doc-#{entry.document.id}"}
        >
          <div class="matter-timeline-date mono">
            <div>{Date.to_iso8601(entry.timeline_date)}</div>
            <div class="muted" style="font-size:11px">
              {if entry.ordering_basis == :document_date, do: "Document date", else: "Upload date"}
            </div>
          </div>
          <div class="body">
            <.link class="title" navigate={~p"/documents/#{entry.document}"}>
              {entry.document.filename}
            </.link>
            <div
              class="desc muted"
              style="display:flex;flex-wrap:wrap;gap:6px;margin-top:4px;align-items:center"
            >
              <span class="pill">{DocumentInterpretation.role_label(entry.link.role)}</span>
              <span
                :if={entry.link_state == :confirmed}
                class="pill verified"
              >
                Confirmed
              </span>
              <span
                :if={entry.link_state == :suggested}
                class="pill review"
              >
                Suggested
              </span>
              <span
                :for={period <- (entry.interpretation && entry.interpretation.periods) || []}
                class="mono dim"
                style="font-size:12px"
              >
                · {period.label}
              </span>
              <span :if={entry.link.rationale} style="font-size:12px">
                · {entry.link.rationale}
              </span>
            </div>
          </div>
          <div class="actions" style="display:flex;gap:6px;flex-wrap:wrap">
            <.link class="btn sm" navigate={~p"/documents/#{entry.document}"}>
              Open brief
            </.link>
            <button
              :if={entry.link_state == :suggested}
              type="button"
              id={"confirm-matter-link-#{entry.link.id}"}
              class="btn sm primary"
              phx-click="confirm_link"
              phx-value-id={entry.link.id}
            >
              Confirm
            </button>
            <button
              :if={entry.link_state == :suggested}
              type="button"
              id={"reject-matter-link-#{entry.link.id}"}
              class="btn sm ghost"
              phx-click="reject_link"
              phx-value-id={entry.link.id}
            >
              Reject
            </button>
            <button
              :if={entry.link_state == :confirmed}
              type="button"
              id={"unlink-matter-doc-#{entry.document.id}"}
              class="btn sm ghost"
              phx-click="unlink_document"
              phx-value-document_id={entry.document.id}
            >
              Unlink
            </button>
          </div>
        </div>
      </section>

      <section class="card" id="matter-link-document-card" style="margin-top:16px">
        <div class="card-head">
          <div class="card-title">Link a document</div>
        </div>
        <p :if={@available_documents == []} class="muted" style="font-size:13px;margin:0">
          All of your uploaded documents are already linked to this matter.
        </p>
        <.form
          :if={@available_documents != []}
          for={%{}}
          as={:link}
          id="matter-link-document-form"
          phx-submit="link_document"
        >
          <div class="invoice-field-pair">
            <.input
              id="matter-link-document-id"
              name="link[document_id]"
              type="select"
              label="Document"
              value=""
              prompt="Choose a document"
              options={Enum.map(@available_documents, &{&1.filename, &1.id})}
              required
            />
            <.input
              id="matter-link-role"
              name="link[role]"
              type="select"
              label="Role in matter"
              value="other"
              options={DocumentInterpretation.role_options()}
            />
          </div>
          <div class="invoice-actions" style="margin-top:12px">
            <span></span>
            <button type="submit" class="btn sm primary">Link document</button>
          </div>
        </.form>
      </section>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("toggle_edit", _params, socket) do
    {:noreply, assign(socket, :editing?, !socket.assigns.editing?)}
  end

  def handle_event("update_matter", %{"financial_matter" => params}, socket) do
    scope = socket.assigns.current_scope

    case Matters.update_matter(scope, socket.assigns.matter, params) do
      {:ok, updated} ->
        {:noreply,
         socket
         |> assign(:editing?, false)
         |> put_flash(:info, "Matter updated")
         |> load_matter(updated)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :form, to_form(changeset))}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "Matter not found")}
    end
  end

  def handle_event("delete_matter", _params, socket) do
    case Matters.delete_matter(socket.assigns.current_scope, socket.assigns.matter) do
      {:ok, _deleted} ->
        {:noreply,
         socket
         |> put_flash(:info, "Matter deleted")
         |> push_navigate(to: ~p"/matters")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Could not delete matter")}
    end
  end

  def handle_event("link_document", %{"link" => %{"document_id" => doc_id} = params}, socket) do
    scope = socket.assigns.current_scope

    with {id, ""} <- Integer.parse(to_string(doc_id)),
         {:ok, _link} <-
           Matters.link_document(scope, socket.assigns.matter.id, id, %{role: params["role"]}) do
      {:noreply,
       socket
       |> put_flash(:info, "Document linked to matter")
       |> reload()}
    else
      _ ->
        {:noreply, put_flash(socket, :error, "Could not link document")}
    end
  end

  def handle_event("confirm_link", %{"id" => link_id}, socket) do
    with {id, ""} <- Integer.parse(to_string(link_id)),
         {:ok, _link} <- Matters.confirm_matter_document(socket.assigns.current_scope, id) do
      {:noreply, socket |> put_flash(:info, "Suggestion confirmed") |> reload()}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not confirm suggestion")}
    end
  end

  def handle_event("reject_link", %{"id" => link_id}, socket) do
    with {id, ""} <- Integer.parse(to_string(link_id)),
         {:ok, _link} <- Matters.reject_matter_document(socket.assigns.current_scope, id) do
      {:noreply, socket |> put_flash(:info, "Suggestion rejected") |> reload()}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not reject suggestion")}
    end
  end

  def handle_event("unlink_document", %{"document_id" => doc_id}, socket) do
    with {id, ""} <- Integer.parse(to_string(doc_id)),
         {:ok, _deleted} <-
           Matters.unlink_document(socket.assigns.current_scope, socket.assigns.matter.id, id) do
      {:noreply, socket |> put_flash(:info, "Document unlinked") |> reload()}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not unlink document")}
    end
  end

  defp reload(socket) do
    matter = Matters.get_matter!(socket.assigns.current_scope, socket.assigns.matter.id)
    load_matter(socket, matter)
  end

  defp load_matter(socket, matter) do
    scope = socket.assigns.current_scope
    timeline = Matters.matter_timeline(scope, matter.id)
    linked_ids = MapSet.new(timeline, & &1.document.id)

    available_docs =
      scope
      |> Documents.list_documents()
      |> Enum.reject(&MapSet.member?(linked_ids, &1.id))

    socket
    |> assign(:matter, matter)
    |> assign(:page_title, matter.title)
    |> assign(:form, to_form(Matters.change_matter(scope, matter)))
    |> assign(:timeline, timeline)
    |> assign(:available_documents, available_docs)
  end

  defp matter_subtitle(matter) do
    [
      matter.issuer,
      matter.subject_label && "Subject: #{matter.subject_label}"
    ]
    |> Enum.filter(& &1)
    |> case do
      [] -> "User-owned matter grouping related documents"
      parts -> Enum.join(parts, " · ")
    end
  end
end
