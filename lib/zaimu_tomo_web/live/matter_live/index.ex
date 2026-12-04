defmodule ZaimuTomoWeb.MatterLive.Index do
  @moduledoc """
  Authenticated index of user-owned financial matters with status filters and
  matter creation.
  """

  use ZaimuTomoWeb, :live_view

  alias ZaimuTomo.Matters
  alias ZaimuTomo.Matters.FinancialMatter
  alias ZaimuTomo.Matters.MatterDocument

  @status_tabs [
    {"all", "All"},
    {"open", "Open"},
    {"settled", "Settled"},
    {"archived", "Archived"}
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Matters")
     |> assign(:current_path, "/matters")
     |> assign(:status_tabs, @status_tabs)
     |> assign(:status_filter, "all")
     |> assign(:show_form?, false)
     |> assign(
       :form,
       to_form(Matters.change_matter(socket.assigns.current_scope, %FinancialMatter{}))
     )
     |> load_matters("all")}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    status = if params["status"] in FinancialMatter.statuses(), do: params["status"], else: "all"

    {:noreply,
     socket
     |> assign(:status_filter, status)
     |> load_matters(status)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} shell={:product}>
      <div class="view-title-row">
        <div>
          <h1 class="view-title">Matters</h1>
          <p class="view-sub">
            Group related invoices, tax assessments, reconciliations, and reminders into a single timeline.
          </p>
        </div>
        <button
          type="button"
          id="new-matter-toggle"
          class="btn primary"
          phx-click="toggle_form"
        >
          {if @show_form?, do: "Close", else: "New matter"}
        </button>
      </div>

      <section :if={@show_form?} class="card" id="matter-create-card" style="margin-top:16px">
        <div class="card-head">
          <div class="card-title">Create a matter</div>
        </div>
        <.form for={@form} id="matter-create-form" phx-submit="create_matter">
          <div class="invoice-fields">
            <.input
              field={@form[:title]}
              label="Title"
              placeholder="e.g. Zurich Income Tax 2025–2026"
              required
            />
            <div class="invoice-field-pair">
              <.input
                field={@form[:kind]}
                type="select"
                label="Kind"
                options={FinancialMatter.kind_options()}
                required
              />
              <.input
                field={@form[:issuer]}
                label="Issuer"
                placeholder="e.g. Steueramt der Stadt Zürich"
              />
            </div>
            <.input
              field={@form[:subject_label]}
              label="Subject (optional)"
              placeholder="Person or entity named on the correspondence"
            />
          </div>
          <div class="invoice-actions" style="margin-top:12px">
            <button type="button" class="btn sm ghost" phx-click="toggle_form">Cancel</button>
            <button type="submit" class="btn sm primary" phx-disable-with="Creating…">
              Create matter
            </button>
          </div>
        </.form>
      </section>

      <nav
        class="invoice-tabs"
        id="matter-status-tabs"
        aria-label="Filter matters"
        style="margin-top:16px"
      >
        <.link
          :for={{key, label} <- @status_tabs}
          patch={if key == "all", do: ~p"/matters", else: ~p"/matters?status=#{key}"}
          class={["invoice-tab", @status_filter == key && "active"]}
          aria-current={if @status_filter == key, do: "page"}
        >
          {label}
        </.link>
      </nav>

      <div :if={@matters == []} class="card empty-state" id="matters-empty" style="margin-top:16px">
        <div class="h">No matters yet</div>
        <div class="muted">
          Create a matter to group related correspondence, provisional bills, and reconciliations.
        </div>
      </div>

      <div :if={@matters != []} class="card" id="matters-list" style="margin-top:16px">
        <div :for={matter <- @matters} class="matter-row" id={"matter-#{matter.id}"}>
          <div class="body">
            <.link class="title" navigate={~p"/matters/#{matter}"}>
              {matter.title}
            </.link>
            <div class="desc muted">
              {FinancialMatter.kind_label(matter.kind)}
              <span :if={matter.issuer}> · {matter.issuer}</span>
              <span :if={matter.subject_label}> · Subject: {matter.subject_label}</span>
              <span> · {doc_counts_label(matter.matter_documents)}</span>
            </div>
          </div>
          <div class="actions">
            <span class="pill">{FinancialMatter.status_label(matter.status)}</span>
            <.link class="btn sm" navigate={~p"/matters/#{matter}"}>Open</.link>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  @impl true
  def handle_event("toggle_form", _params, socket) do
    {:noreply, assign(socket, :show_form?, !socket.assigns.show_form?)}
  end

  def handle_event("create_matter", %{"financial_matter" => params}, socket) do
    scope = socket.assigns.current_scope

    case Matters.create_matter(scope, params) do
      {:ok, matter} ->
        {:noreply,
         socket
         |> put_flash(:info, "Matter created")
         |> push_navigate(to: ~p"/matters/#{matter}")}

      {:error, changeset} ->
        {:noreply, assign(socket, :form, to_form(changeset))}
    end
  end

  defp load_matters(socket, status) do
    opts = if status == "all", do: [], else: [status: status]
    assign(socket, :matters, Matters.list_matters(socket.assigns.current_scope, opts))
  end

  defp doc_counts_label(links) do
    confirmed = Enum.count(links, &(MatterDocument.state(&1) == :confirmed))
    suggested = Enum.count(links, &(MatterDocument.state(&1) == :suggested))

    base = "#{confirmed} #{if confirmed == 1, do: "document", else: "documents"}"
    if suggested > 0, do: "#{base} (#{suggested} suggested)", else: base
  end
end
