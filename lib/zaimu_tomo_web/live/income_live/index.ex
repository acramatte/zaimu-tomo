defmodule ZaimuTomoWeb.IncomeLive.Index do
  use ZaimuTomoWeb, :live_view

  alias ZaimuTomo.Income
  alias ZaimuTomo.Income.IncomeRecord

  @impl true
  def render(assigns) do
    ~H"""
    <h1 class="view-title">Income</h1>
    <p class="view-sub">
      Monthly pay from your payslips. Disposable income on the dashboard starts from these.
    </p>

    <div class="grid grid-12" style="margin-top:20px">
      <div class="card span-7">
        <div class="card-head">
          <div class="card-title">Recorded months</div>
          <div class="card-meta">Gross − contributions − tax at source = net pay</div>
        </div>

        <div :if={@records == []} class="empty-state" id="income-empty">
          <div class="h">No income recorded yet</div>
          <div class="muted">
            Add a month from your payslip: gross pay, social contributions, and any tax withheld at source.
          </div>
        </div>

        <div :for={record <- @records} class="feed-item" id={"income-#{record.id}"}>
          <div class="stat">{Calendar.strftime(record.month, "%b")}</div>
          <div class="body">
            <div class="title">
              {record.source} <span class="muted">· {Calendar.strftime(record.month, "%B %Y")}</span>
            </div>
            <div class="desc muted">
              Gross {fmt_cents(record.gross_cents, record.currency)} · contributions {fmt_cents(
                record.social_contributions_cents,
                record.currency
              )}{if record.withholding_tax_cents > 0,
                do: " · tax #{fmt_cents(record.withholding_tax_cents, record.currency)}"}
            </div>
          </div>
          <div class="actions">
            <span class="amt">{fmt_cents(IncomeRecord.net_cents(record), record.currency)}</span>
            <button
              type="button"
              class="btn sm"
              id={"edit-income-#{record.id}"}
              phx-click="edit"
              phx-value-id={record.id}
            >
              Edit
            </button>
            <button
              type="button"
              class="btn sm ghost"
              id={"delete-income-#{record.id}"}
              phx-click="delete"
              phx-value-id={record.id}
              data-confirm={"Delete #{record.source}, #{Calendar.strftime(record.month, "%B %Y")}?"}
            >
              Delete
            </button>
          </div>
        </div>
      </div>

      <div class="card span-5">
        <div class="card-head">
          <div class="card-title">{if @editing, do: "Edit month", else: "Add a month"}</div>
        </div>
        <.form for={@form} id="income-form" phx-change="validate" phx-submit="save">
          <div style="display:grid;gap:12px">
            <.input
              field={@form[:month]}
              type="month"
              label="Month"
              value={month_value(@form[:month].value)}
              required
            />
            <.input field={@form[:source]} label="Source" placeholder="Employer name" required />
            <.input field={@form[:currency]} label="Currency" maxlength="3" required />
            <.input
              field={@form[:gross]}
              type="number"
              step="0.01"
              min="0"
              label="Gross pay"
              placeholder="0.00"
              required
            />
            <.input
              field={@form[:social_contributions]}
              type="number"
              step="0.01"
              min="0"
              label="Social contributions withheld"
              placeholder="0.00"
            />
            <p class="muted" style="margin:-4px 0 0;font-size:12px">
              AVS/AI/APG, AC, LPP, and AANP together, as on the payslip.
            </p>
            <.input
              field={@form[:withholding_tax]}
              type="number"
              step="0.01"
              min="0"
              label="Tax withheld at source"
              placeholder="0.00"
            />
          </div>
          <div style="margin-top:16px;display:flex;gap:8px">
            <.button type="submit" variant="primary" phx-disable-with="Saving...">
              {if @editing, do: "Save month", else: "Add month"}
            </.button>
            <button :if={@editing} type="button" class="btn" phx-click="cancel_edit">
              Cancel
            </button>
          </div>
        </.form>
        <p class="muted" style="margin:14px 0 0;font-size:12px">
          Tax bills, LAMal premiums, and contributions you pay yourself are invoices: book them
          with a mandatory charge on the invoice page.
        </p>
      </div>
    </div>
    """
  end

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Income")
     |> assign(:current_path, "/income")
     |> assign_records()
     |> reset_form()}
  end

  @impl true
  def handle_event("validate", %{"income_record" => params}, socket) do
    changeset = Income.change_income_record(socket.assigns.editing || new_record(socket), params)
    {:noreply, assign(socket, :form, to_form(changeset, action: :validate))}
  end

  def handle_event("save", %{"income_record" => params}, socket) do
    scope = socket.assigns.current_scope

    result =
      case socket.assigns.editing do
        nil -> Income.create_income_record(scope, params)
        record -> Income.update_income_record(scope, record, params)
      end

    case result do
      {:ok, _record} ->
        {:noreply,
         socket
         |> put_flash(:info, "Income saved.")
         |> assign_records()
         |> reset_form()}

      {:error, changeset} ->
        {:noreply, assign(socket, :form, to_form(changeset))}
    end
  end

  def handle_event("edit", %{"id" => id}, socket) do
    record = socket.assigns.current_scope |> Income.get_income_record!(id)

    {:noreply,
     socket
     |> assign(:editing, record)
     |> assign(
       :form,
       record |> IncomeRecord.with_amounts() |> Income.change_income_record() |> to_form()
     )}
  end

  def handle_event("cancel_edit", _params, socket), do: {:noreply, reset_form(socket)}

  def handle_event("delete", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope
    {:ok, _record} = Income.delete_income_record(scope, Income.get_income_record!(scope, id))

    socket = assign_records(socket)

    socket =
      if socket.assigns.editing && to_string(socket.assigns.editing.id) == id,
        do: reset_form(socket),
        else: socket

    {:noreply, put_flash(socket, :info, "Income deleted.")}
  end

  defp assign_records(socket) do
    assign(socket, :records, Income.list_income_records(socket.assigns.current_scope))
  end

  defp reset_form(socket) do
    socket
    |> assign(:editing, nil)
    |> assign(:form, socket |> new_record() |> Income.change_income_record() |> to_form())
  end

  defp new_record(socket) do
    %IncomeRecord{
      month: Date.beginning_of_month(Date.utc_today()),
      currency: socket.assigns.current_scope.user.base_currency
    }
  end

  # `<input type="month">` shows only a `YYYY-MM` value.
  defp month_value(%Date{} = date), do: Calendar.strftime(date, "%Y-%m")
  defp month_value(<<month::binary-size(7), _::binary>>), do: month
  defp month_value(value), do: value
end
