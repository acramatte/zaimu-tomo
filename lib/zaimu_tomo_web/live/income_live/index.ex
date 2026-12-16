defmodule ZaimuTomoWeb.IncomeLive.Index do
  use ZaimuTomoWeb, :live_view

  alias ZaimuTomo.Income
  alias ZaimuTomo.Income.IncomeRecord
  alias ZaimuTomo.Payslips
  alias ZaimuTomo.Payslips.Payslip
  alias ZaimuTomoWeb.ProcessingRefresh

  @max_file_size_mb 20
  @stale_review "This payslip changed, so its review was closed."

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.flash_group flash={@flash} />
    <h1 class="view-title">Income</h1>
    <p class="view-sub">
      Monthly pay from your payslips. Disposable income on the dashboard starts from these.
    </p>

    <div class="grid grid-12" style="margin-top:20px">
      <div class="card span-12" id="payslips">
        <div class="card-head">
          <div class="card-title">Payslips</div>
          <div class="card-meta">Read automatically · counted once you confirm the figures</div>
        </div>

        <.form for={%{}} id="payslip-upload-form" phx-change="validate_upload" phx-submit="upload">
          <div class="drop-zone" phx-drop-target={@uploads.payslip.ref}>
            <label for={@uploads.payslip.ref} style="cursor:pointer;display:block">
              <.live_file_input upload={@uploads.payslip} class="sr-only" />
              <div class="glyph">+</div>
              <div class="h">Drop a payslip PDF or photo</div>
              <div class="sub">One payslip per file · click to <span class="kbd">browse</span></div>
            </label>
          </div>
          <div
            :for={entry <- @uploads.payslip.entries}
            class="statement-upload-entry"
            id={"payslip-upload-entry-#{entry.ref}"}
          >
            <span class="name">{entry.client_name}</span>
            <progress value={entry.progress} max="100" />
            <button
              type="button"
              class="btn sm"
              phx-click="cancel_upload"
              phx-value-ref={entry.ref}
              aria-label="Remove file"
            >
              ×
            </button>
            <p
              :for={err <- upload_errors(@uploads.payslip, entry)}
              role="alert"
              class="statement-upload-error"
            >
              {upload_error_label(err)}
            </p>
          </div>
          <p
            :for={err <- upload_errors(@uploads.payslip)}
            role="alert"
            class="statement-upload-error"
          >
            {upload_error_label(err)}
          </p>
          <div :if={@uploads.payslip.entries != []} style="margin-top:12px">
            <.button
              type="submit"
              variant="primary"
              disabled={has_upload_errors?(@uploads.payslip)}
              phx-disable-with="Uploading..."
            >
              Upload and read
            </.button>
          </div>
        </.form>

        <div
          :for={%{payslip: payslip, status: status} <- @payslips}
          class={["feed-item", status == :processing && "processing"]}
          id={"payslip-#{payslip.id}"}
        >
          <div class="stat">{payslip_stat(payslip)}</div>
          <div class="body">
            <div class="title">
              {payslip_title(payslip)}
              <.status_pill status={payslip_pill(payslip, status)} />
            </div>
            <div class="desc">{payslip_detail(payslip, status)}</div>
          </div>
          <div class="actions">
            <div class="row-actions">
              <button
                :if={status == :ready and is_nil(payslip.income_record)}
                type="button"
                class="btn sm primary"
                id={"review-payslip-#{payslip.id}"}
                phx-click="review_payslip"
                phx-value-id={payslip.id}
              >
                Review
              </button>
              <button
                :if={status in [:failed, :stalled] and is_nil(payslip.income_record)}
                type="button"
                class="btn sm"
                id={"retry-payslip-#{payslip.id}"}
                phx-click="retry_payslip"
                phx-value-id={payslip.id}
              >
                Read again
              </button>
              <button
                :if={
                  status == :ready and
                    Payslips.retryable?(
                      status,
                      Payslips.check(payslip),
                      not is_nil(payslip.income_record)
                    )
                }
                type="button"
                class="icon-btn"
                id={"retry-payslip-#{payslip.id}"}
                phx-click="retry_payslip"
                phx-value-id={payslip.id}
                aria-label="Read the payslip again"
                title="Read again"
              >
                <.icon name="hero-arrow-path" class="w-4 h-4" />
              </button>
              <a
                class="icon-btn"
                href={~p"/payslips/#{payslip.id}/file"}
                target="_blank"
                aria-label="Open payslip"
                title="Open payslip"
              >
                <.icon name="hero-eye" class="w-4 h-4" />
              </a>
              <button
                type="button"
                class="icon-btn icon-btn-danger"
                id={"delete-payslip-#{payslip.id}"}
                phx-click="delete_payslip"
                phx-value-id={payslip.id}
                data-confirm={"Delete the payslip #{payslip.filename}? A month confirmed from it stays."}
                aria-label="Delete payslip"
                title="Delete"
              >
                <.icon name="hero-trash" class="w-4 h-4" />
              </button>
            </div>
          </div>
        </div>
      </div>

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
            <div class="desc">
              Gross {fmt_cents(record.gross_cents, record.currency)} · contributions {fmt_cents(
                record.social_contributions_cents,
                record.currency
              )}{if record.withholding_tax_cents > 0,
                do: " · tax #{fmt_cents(record.withholding_tax_cents, record.currency)}"}
            </div>
          </div>
          <div class="actions income-actions">
            <span class="amt">{fmt_cents(IncomeRecord.net_cents(record), record.currency)}</span>
            <div class="row-actions">
              <a
                :if={record.payslip_id}
                class="icon-btn"
                href={~p"/payslips/#{record.payslip_id}/file"}
                target="_blank"
                id={"income-payslip-#{record.id}"}
                aria-label="Open the payslip"
                title="Open payslip"
              >
                <.icon name="hero-document-text" class="w-4 h-4" />
              </a>
              <button
                type="button"
                class="icon-btn"
                id={"edit-income-#{record.id}"}
                phx-click="edit"
                phx-value-id={record.id}
                aria-label="Edit month"
                title="Edit"
              >
                <.icon name="hero-pencil-square" class="w-4 h-4" />
              </button>
              <button
                type="button"
                class="icon-btn icon-btn-danger"
                id={"delete-income-#{record.id}"}
                phx-click="delete"
                phx-value-id={record.id}
                data-confirm={"Delete #{record.source}, #{Calendar.strftime(record.month, "%B %Y")}?"}
                aria-label="Delete month"
                title="Delete"
              >
                <.icon name="hero-trash" class="w-4 h-4" />
              </button>
            </div>
          </div>
        </div>
      </div>

      <div class="card span-5">
        <div class="card-head">
          <div class="card-title">{form_title(@editing, @confirming)}</div>
        </div>
        <p
          :if={@confirming}
          class="muted"
          id="income-confirming"
          style="margin:0 0 12px;font-size:13px"
        >
          Read from <a href={~p"/payslips/#{@confirming.id}/file"} target="_blank">{@confirming.filename}</a>.
          Check each figure against the payslip before saving; only saved figures count.
          <span :if={match?({:off_by, _}, Payslips.check(@confirming))} class="over">
            The figures read do not add up to the net pay
            ({fmt_cents_delta(elem(Payslips.check(@confirming), 1))}).
          </span>
        </p>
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
              {cond do
                @editing -> "Save month"
                @confirming -> "Confirm as income"
                true -> "Add month"
              end}
            </.button>
            <button :if={@editing || @confirming} type="button" class="btn" phx-click="cancel_edit">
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
    if connected?(socket), do: Payslips.subscribe(socket.assigns.current_scope)

    {:ok,
     socket
     |> assign(:page_title, "Income")
     |> assign(:current_path, "/income")
     |> allow_upload(:payslip,
       accept: Payslips.accepted_extensions(),
       max_file_size: @max_file_size_mb * 1_000_000,
       max_entries: 1
     )
     |> assign_records()
     |> reset_form()}
  end

  @impl true
  def handle_info({:payslip_updated, id}, socket),
    do: {:noreply, socket |> assign_records() |> end_stale_review(id)}

  def handle_info(:refresh_processing, socket),
    do: {:noreply, ProcessingRefresh.on_tick(socket, &assign_records/1)}

  @impl true
  def handle_event("validate", %{"income_record" => params}, socket) do
    changeset = Income.change_income_record(socket.assigns.editing || new_record(socket), params)
    {:noreply, assign(socket, :form, to_form(changeset, action: :validate))}
  end

  def handle_event("save", %{"income_record" => params}, socket) do
    scope = socket.assigns.current_scope

    result =
      case socket.assigns.editing do
        nil -> Income.create_income_record(scope, params, socket.assigns.confirming)
        record -> Income.update_income_record(scope, record, params)
      end

    case result do
      {:ok, _record} ->
        {:noreply,
         socket
         |> put_flash(:info, "Income saved.")
         |> assign_records()
         |> reset_form()}

      {:error, :payslip_not_ready} ->
        {:noreply,
         socket
         |> put_flash(:error, "This payslip changed while you reviewed it, so nothing was saved.")
         |> assign_records()
         |> reset_form()}

      {:error, changeset} ->
        {:noreply, assign(socket, :form, to_form(changeset))}
    end
  end

  def handle_event("validate_upload", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :payslip, ref)}

  def handle_event("upload", _params, socket) do
    if has_upload_errors?(socket.assigns.uploads.payslip),
      do: {:noreply, put_flash(socket, :error, "Fix the file error before uploading.")},
      else: upload(socket)
  end

  def handle_event("review_payslip", %{"id" => id}, socket) do
    with {:ok, payslip} <- Payslips.fetch_payslip(socket.assigns.current_scope, id),
         %{extracted_at: %DateTime{}} <- payslip do
      changeset =
        Income.change_income_record(new_record(socket), Income.attrs_from_payslip(payslip))

      {:noreply,
       socket
       |> assign(:editing, nil)
       |> assign(:confirming, payslip)
       |> assign(:form, to_form(changeset))}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("retry_payslip", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    socket =
      with {:ok, payslip} <- Payslips.fetch_payslip(scope, id),
           {:ok, _payslip} <- Payslips.retry_extraction(scope, payslip) do
        socket |> close_review(id) |> put_flash(:info, "Reading the payslip again.")
      else
        _ -> put_flash(socket, :error, "This payslip cannot be read again.")
      end

    {:noreply, assign_records(socket)}
  end

  def handle_event("delete_payslip", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    with {:ok, payslip} <- Payslips.fetch_payslip(scope, id) do
      Payslips.delete_payslip(scope, payslip)
    end

    {:noreply,
     socket |> close_review(id) |> put_flash(:info, "Payslip deleted.") |> assign_records()}
  end

  def handle_event("edit", %{"id" => id}, socket) do
    record = socket.assigns.current_scope |> Income.get_income_record!(id)

    {:noreply,
     socket
     |> assign(:editing, record)
     |> assign(:confirming, nil)
     |> assign(:form, record |> Income.change_income_record() |> to_form())}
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

  defp upload(socket) do
    scope = socket.assigns.current_scope

    results =
      consume_uploaded_entries(socket, :payslip, fn %{path: path}, entry ->
        {:ok, Payslips.upload_payslip(scope, path, entry.client_name)}
      end)

    socket =
      case results do
        [{:ok, _payslip}] ->
          put_flash(socket, :info, "Payslip uploaded. Reading it now.")

        [{:error, {:already_uploaded, _}}] ->
          put_flash(socket, :info, "This payslip is already uploaded.")

        [{:error, _reason}] ->
          put_flash(socket, :error, "Unable to store the payslip. Try again.")

        [] ->
          put_flash(socket, :error, "Choose a payslip file first.")
      end

    {:noreply, assign_records(socket)}
  end

  defp assign_records(socket) do
    scope = socket.assigns.current_scope
    payslips = Payslips.list_payslips(scope)

    socket
    |> assign(:records, Income.list_income_records(scope))
    |> assign(:payslips, payslips)
    |> ProcessingRefresh.schedule(Enum.any?(payslips, &(&1.status == :processing)))
  end

  # Ends the review of a payslip that was read again, deleted, or is no longer
  # ready, so its form never saves figures the payslip no longer holds.
  defp end_stale_review(%{assigns: %{confirming: %Payslip{id: id} = reviewed}} = socket, id) do
    case Enum.find(socket.assigns.payslips, &(&1.payslip.id == id)) do
      %{payslip: payslip, status: :ready} ->
        if Payslip.reading(payslip) == Payslip.reading(reviewed),
          do: socket,
          else: socket |> put_flash(:error, @stale_review) |> reset_form()

      _ ->
        socket |> put_flash(:error, @stale_review) |> reset_form()
    end
  end

  defp end_stale_review(socket, _id), do: socket

  defp close_review(socket, id) do
    if socket.assigns.confirming && to_string(socket.assigns.confirming.id) == id,
      do: reset_form(socket),
      else: socket
  end

  defp has_upload_errors?(upload) do
    upload_errors(upload) != [] or Enum.any?(upload.entries, &(upload_errors(upload, &1) != []))
  end

  defp reset_form(socket) do
    socket
    |> assign(:editing, nil)
    |> assign(:confirming, nil)
    |> assign(:form, socket |> new_record() |> Income.change_income_record() |> to_form())
  end

  defp new_record(socket) do
    %IncomeRecord{
      month: Date.beginning_of_month(Date.utc_today()),
      currency: socket.assigns.current_scope.user.base_currency
    }
  end

  defp form_title(%IncomeRecord{}, _confirming), do: "Edit month"
  defp form_title(nil, %{}), do: "Confirm payslip"
  defp form_title(nil, nil), do: "Add a month"

  defp payslip_title(%{employer: employer, month: %Date{} = month}) when is_binary(employer),
    do: "#{employer} · #{Calendar.strftime(month, "%B %Y")}"

  defp payslip_title(payslip), do: payslip.filename

  defp payslip_stat(%{month: %Date{} = month}), do: Calendar.strftime(month, "%b")

  defp payslip_stat(payslip),
    do: payslip.filename |> Path.extname() |> String.trim_leading(".") |> String.upcase()

  # One word per row: what the payslip needs next, or that it already counts.
  defp payslip_pill(%{income_record: %IncomeRecord{}}, _status), do: "confirmed"
  defp payslip_pill(_payslip, :ready), do: "review"
  defp payslip_pill(_payslip, status), do: Atom.to_string(status)

  defp payslip_detail(%{income_record: %IncomeRecord{}} = payslip, _status),
    do:
      "Net paid #{fmt_cents(payslip.net_paid_cents, payslip.currency)} · counted in disposable income"

  defp payslip_detail(_payslip, :processing), do: "Reading the payslip…"

  defp payslip_detail(payslip, :stalled),
    do: "Reading stopped before it finished · #{payslip.filename}"

  defp payslip_detail(payslip, :failed),
    do: "Could not read it: #{Payslips.describe_failure(payslip.failure_code)}"

  defp payslip_detail(payslip, :ready) do
    figures =
      "Gross #{fmt_cents(payslip.gross_cents, payslip.currency)} · net paid " <>
        fmt_cents(payslip.net_paid_cents, payslip.currency)

    case Payslips.check(payslip) do
      :balanced -> figures <> " · check the figures to count them"
      {:off_by, gap} -> figures <> " · figures do not add up (#{fmt_cents_delta(gap)})"
    end
  end

  defp upload_error_label(:too_large), do: "The file is larger than #{@max_file_size_mb} MB."

  defp upload_error_label(:not_accepted),
    do: "Upload a PDF or a photo (JPG or PNG) of the payslip."

  defp upload_error_label(:too_many_files), do: "Upload one payslip at a time."
  defp upload_error_label(_error), do: "The file could not be uploaded."

  # `<input type="month">` shows only a `YYYY-MM` value.
  defp month_value(%Date{} = date), do: Calendar.strftime(date, "%Y-%m")
  defp month_value(<<month::binary-size(7), _::binary>>), do: month
  defp month_value(value), do: value
end
