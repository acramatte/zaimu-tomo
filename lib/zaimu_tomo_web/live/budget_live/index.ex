defmodule ZaimuTomoWeb.BudgetLive.Index do
  @moduledoc """
  Budgets and spending plan anchored to disposable income: savings-rate target,
  needs vs. wants allocation, and optional monthly or annual (year-to-date)
  category ceilings.
  """
  use ZaimuTomoWeb, :live_view

  alias Ecto.Changeset
  alias ZaimuTomo.Accounting
  alias ZaimuTomo.Budgets
  alias ZaimuTomo.Budgets.CategoryBudget
  alias ZaimuTomoWeb.Spending

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.flash_group flash={@flash} />
    <h1 class="view-title">Budgets &amp; <span class="accent">plan</span></h1>
    <p class="view-sub">
      Savings target, needs vs. wants, and optional category ceilings built on disposable income
    </p>

    <div class="grid grid-12" style="margin-top:20px">
      <div class="card span-7" id="budget-plan-summary">
        <div class="month-nav">
          <.link
            patch={~p"/budgets?month=#{@prev_month}"}
            class="btn sm ghost"
            aria-label="Previous month"
          >
            ← {Calendar.strftime(Spending.shift_month(@month_start, -1), "%b")}
          </.link>
          <div class="month-nav-label">{@month_label}</div>
          <.link
            :if={!@is_current_month}
            patch={~p"/budgets?month=#{@next_month}"}
            class="btn sm ghost"
            aria-label="Next month"
          >
            {Calendar.strftime(Spending.shift_month(@month_start, 1), "%b")} →
          </.link>
          <span :if={@is_current_month} class="btn sm ghost disabled" aria-disabled="true">
            → next
          </span>
        </div>

        <div class="budget-kpis">
          <div class="budget-kpi" id="kpi-savings-rate">
            <div class="label">Savings rate</div>
            <div class="budget-kpi-value tnum mono">
              {rate_label(@overview.month.savings_rate)}
            </div>
            <div class="budget-kpi-sub">
              <span>{@overview.month_start.year} YTD: {rate_label(@overview.ytd.savings_rate)}</span>
              <span
                :if={@overview.month.savings_status}
                class={["budget-status-pill", @overview.month.savings_status]}
              >
                {savings_status_label(@overview.month.savings_status)}
              </span>
            </div>
            <div :if={!@overview.month.has_income} class="budget-kpi-note muted">
              <.link navigate={~p"/income"}>Add income</.link> to track targets.
            </div>
            <div
              :if={@overview.month.has_income && @overview.month.savings_target_pct}
              class="budget-kpi-note muted"
            >
              Target {@overview.month.savings_target_pct}%
            </div>
          </div>

          <div class="budget-kpi" id="kpi-left-to-spend">
            <div class="label">
              {if @overview.plan.savings_target_pct,
                do: "Left to spend",
                else: "Disposable income"}
            </div>
            <div class={[
              "budget-kpi-value tnum mono",
              @overview.month.remaining_to_spend_cents &&
                @overview.month.remaining_to_spend_cents < 0 && "over"
            ]}>
              {left_to_spend_value(@overview.month)}
            </div>
            <div class="budget-kpi-sub">
              {left_to_spend_meta(
                @overview.month,
                @overview.ytd,
                @overview.month_start.year,
                @overview.plan.savings_target_pct
              )}
            </div>
          </div>

          <div class="budget-kpi" id="kpi-wants-share">
            <div class="label">Wants share</div>
            <div class={[
              "budget-kpi-value tnum mono",
              @overview.month.wants_status == :over && "over"
            ]}>
              {wants_headline(@overview.month)}
            </div>
            <div class="budget-kpi-sub">
              <span>{wants_sublabel(@overview.month, @overview.ytd, @overview.month_start.year)}</span>
            </div>
            <div
              :if={!is_nil(@overview.month.wants_bar_pct)}
              class={["budget-bar", @overview.month.wants_bar_class]}
              style="margin-top:8px"
            >
              <div class="fill" style={"width:#{Float.round(@overview.month.wants_bar_pct, 1)}%"}>
              </div>
            </div>
          </div>
        </div>

        <div
          :if={@overview.month.disposable_cents > 0}
          class="budget-allocation-block"
          id="budget-allocation-bar"
        >
          <.allocation_bar period={@overview.month} mode={:disposable} />
        </div>
        <div
          :if={@overview.month.disposable_cents <= 0 && @overview.month.other_spending_cents > 0}
          class="budget-allocation-block"
          id="budget-allocation-bar"
        >
          <.allocation_bar period={@overview.month} mode={:ordinary} />
        </div>

        <div class="budget-row disposable-row spending-row-labels" aria-hidden="true">
          <div class="name">Allocation</div>
          <div class="num">{Calendar.strftime(@month_start, "%b")}</div>
          <div class="num">{@overview.month_start.year} YTD</div>
        </div>
        <div class="budget-row disposable-row" id="plan-row-disposable">
          <div class="name">Disposable income</div>
          <div class="num">
            {fmt_cents(@overview.month.disposable_cents, @overview.currency)}
          </div>
          <div class="num">
            {fmt_cents(@overview.ytd.disposable_cents, @overview.currency)}
          </div>
        </div>
        <div class="budget-row disposable-row" id="plan-row-needs">
          <div class="name">
            <span class="allocation-swatch seg-needs" aria-hidden="true"></span> Needs
          </div>
          <div class="num">{fmt_cents(@overview.month.needs_cents, @overview.currency)}</div>
          <div class="num">{fmt_cents(@overview.ytd.needs_cents, @overview.currency)}</div>
        </div>
        <div class="budget-row disposable-row" id="plan-row-wants">
          <div class="name">
            <span class="allocation-swatch seg-wants" aria-hidden="true"></span>
            Wants
            <span
              :if={@overview.plan.wants_limit_pct}
              class={["budget-chip", @overview.month.wants_bar_class || ""]}
            >
              limit {@overview.plan.wants_limit_pct}%
            </span>
          </div>
          <div class="num">{fmt_cents(@overview.month.wants_cents, @overview.currency)}</div>
          <div class="num">{fmt_cents(@overview.ytd.wants_cents, @overview.currency)}</div>
        </div>
        <div
          :if={@overview.month.unclassified_cents != 0 || @overview.ytd.unclassified_cents != 0}
          class="budget-row disposable-row"
          id="plan-row-unclassified"
        >
          <div class="name">
            <span class="allocation-swatch seg-unclassified" aria-hidden="true"></span>
            Unclassified spending
          </div>
          <div class="num">
            {fmt_cents(@overview.month.unclassified_cents, @overview.currency)}
          </div>
          <div class="num">
            {fmt_cents(@overview.ytd.unclassified_cents, @overview.currency)}
          </div>
        </div>
        <div class="budget-row disposable-row total" id="plan-row-savings">
          <div class="name">Savings</div>
          <div class="num">{fmt_cents(@overview.month.savings_cents, @overview.currency)}</div>
          <div class="num">{fmt_cents(@overview.ytd.savings_cents, @overview.currency)}</div>
        </div>
        <div class="budget-row disposable-row" id="plan-row-savings-rate">
          <div class="name muted">
            Savings rate
            <span :if={@overview.plan.savings_target_pct} class="muted">
              (target {@overview.plan.savings_target_pct}%)
            </span>
          </div>
          <div class="num dim">{rate_label(@overview.month.savings_rate)}</div>
          <div class="num dim">{rate_label(@overview.ytd.savings_rate)}</div>
        </div>

        <p class="muted" style="margin:12px 0 0;font-size:12px">
          Counts posted invoices and confirmed income. Compulsory charges (taxes, LAMal, social
          contributions) are deducted before disposable income.
        </p>
      </div>

      <div class="card span-5" id="plan-targets-card">
        <div class="card-head">
          <div class="card-title">Disposable income targets</div>
          <div class="card-meta">Optional percentages</div>
        </div>
        <.form
          for={@plan_form}
          id="spending-plan-form"
          phx-change="validate_plan"
          phx-submit="save_plan"
        >
          <div style="display:grid;gap:12px">
            <.input
              field={@plan_form[:savings_target_pct]}
              type="number"
              min="0"
              max="100"
              step="1"
              label="Savings target (% of disposable income)"
              placeholder="e.g. 25"
            />
            <.input
              field={@plan_form[:wants_limit_pct]}
              type="number"
              min="0"
              max="100"
              step="1"
              label="Wants guardrail (% of disposable income)"
              placeholder="e.g. 20"
            />
          </div>
          <p :if={@plan_remainder_hint} id="plan-remainder-hint" class="muted budget-form-hint">
            {@plan_remainder_hint}
          </p>
          <div style="margin-top:16px">
            <.button type="submit" variant="primary" phx-disable-with="Saving...">
              Save targets
            </.button>
          </div>
        </.form>
      </div>
    </div>

    <div class="grid grid-12" style="margin-top:18px">
      <div class="card span-7" id="category-budgets">
        <div class="card-head">
          <div class="card-title">Category ceilings</div>
          <div class="card-meta">
            {if @overview.over_count > 0,
              do: "#{@overview.over_count} over ceiling",
              else: "Optional monthly or annual YTD caps"}
          </div>
        </div>

        <div
          :if={@overview.category_budgets == []}
          id="category-budgets-empty"
          class="empty-state"
        >
          <div class="h">No category ceilings yet</div>
          <div class="muted">
            Ceilings are optional. Use monthly caps for routine spending or annual caps for lumpy
            expenses like travel or health.
          </div>
        </div>

        <div
          :for={item <- @overview.category_budgets}
          class="budget-ceiling-item"
          id={"category-budget-#{item.budget.id}"}
        >
          <div class="budget-ceiling-head">
            <div class="budget-ceiling-name">
              <span
                class="cat-dot"
                style={"background:#{Spending.category_color(item.budget.category)}"}
              ></span>
              <span>{item.budget.category}</span>
              <span class="budget-period-tag">
                {ceiling_period_label(item.budget.period, @month_start.year)}
              </span>
            </div>
            <div class="row-actions">
              <button
                type="button"
                class="icon-btn"
                id={"edit-category-budget-#{item.budget.id}"}
                phx-click="edit_budget"
                phx-value-id={item.budget.id}
                aria-label={"Edit #{item.budget.category} ceiling"}
                title="Edit"
              >
                <.icon name="hero-pencil-square" class="w-4 h-4" />
              </button>
              <button
                type="button"
                class="icon-btn icon-btn-danger"
                id={"delete-category-budget-#{item.budget.id}"}
                phx-click="delete_budget"
                phx-value-id={item.budget.id}
                data-confirm={"Delete the ceiling for #{item.budget.category}?"}
                aria-label={"Delete #{item.budget.category} ceiling"}
                title="Delete"
              >
                <.icon name="hero-trash" class="w-4 h-4" />
              </button>
            </div>
          </div>
          <div class="budget-ceiling-meta mono tnum">
            <span>
              {fmt_cents(item.spent_cents, item.currency)}
              <span class="dim">/ {fmt_cents(item.limit_cents, item.currency)}</span>
            </span>
            <span class={if item.remaining_cents < 0, do: "over", else: "dim"}>
              {remaining_label(item.remaining_cents, item.currency)}
            </span>
          </div>
          <div class={["budget-bar", item.bar_class]}>
            <div class="fill" style={"width:#{Float.round(item.bar_pct, 1)}%"}></div>
          </div>
        </div>
      </div>

      <div class="card span-5" id="category-budget-form-card">
        <div class="card-head">
          <div class="card-title">
            {if @editing_budget, do: "Edit ceiling", else: "Add a ceiling"}
          </div>
        </div>
        <.form
          for={@budget_form}
          id="category-budget-form"
          phx-change="validate_budget"
          phx-submit="save_budget"
        >
          <div style="display:grid;gap:12px">
            <.input
              field={@budget_form[:category]}
              label="Category"
              placeholder="e.g. Travel, Groceries, Software"
              list="budget-category-suggestions"
              autocomplete="off"
              required
            />
            <datalist id="budget-category-suggestions">
              <option :for={category <- @categories} value={category} />
            </datalist>
            <.input
              field={@budget_form[:period]}
              type="select"
              label="Period"
              options={CategoryBudget.period_options()}
              required
            />
            <.input
              field={@budget_form[:limit]}
              type="number"
              step="0.01"
              min="0.01"
              label={"Ceiling (#{@overview.currency})"}
              placeholder="0.00"
              required
            />
          </div>
          <div style="margin-top:16px;display:flex;gap:8px">
            <.button type="submit" variant="primary" phx-disable-with="Saving...">
              {if @editing_budget, do: "Save ceiling", else: "Add ceiling"}
            </.button>
            <button
              :if={@editing_budget}
              type="button"
              class="btn"
              phx-click="cancel_edit_budget"
            >
              Cancel
            </button>
          </div>
        </.form>
        <p class="muted budget-form-hint">
          Matches posted journal entries by category name (case-insensitive). Mixed currencies are
          summed as equivalent in {@overview.currency}.
        </p>
      </div>
    </div>
    """
  end

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    if connected?(socket), do: Accounting.subscribe_journal_entries(scope)

    {:ok,
     socket
     |> assign(:page_title, "Budgets")
     |> assign(:current_path, "/budgets")
     |> assign(:editing_budget, nil)
     |> assign_month(Date.beginning_of_month(Date.utc_today()))
     |> reset_plan_form()
     |> reset_budget_form()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, assign_month(socket, Spending.selected_month(params))}
  end

  @impl true
  def handle_info({:journal_entry_posted, _id}, socket) do
    {:noreply, assign_month(socket, socket.assigns.month_start)}
  end

  @impl true
  def handle_event("validate_plan", %{"spending_plan" => params}, socket) do
    changeset = Budgets.change_spending_plan(socket.assigns.overview.plan, params)
    {:noreply, assign_plan_form(socket, changeset, action: :validate)}
  end

  def handle_event("save_plan", %{"spending_plan" => params}, socket) do
    case Budgets.save_spending_plan(socket.assigns.current_scope, params) do
      {:ok, _plan} ->
        {:noreply,
         socket
         |> put_flash(:info, "Plan targets saved.")
         |> assign_month(socket.assigns.month_start)
         |> reset_plan_form()}

      {:error, changeset} ->
        {:noreply, assign_plan_form(socket, changeset)}
    end
  end

  def handle_event("validate_budget", %{"category_budget" => params}, socket) do
    target = socket.assigns.editing_budget || %CategoryBudget{}
    changeset = Budgets.change_category_budget(target, params)
    {:noreply, assign(socket, :budget_form, to_form(changeset, action: :validate))}
  end

  def handle_event("save_budget", %{"category_budget" => params}, socket) do
    scope = socket.assigns.current_scope

    result =
      case socket.assigns.editing_budget do
        nil -> Budgets.create_category_budget(scope, params)
        budget -> Budgets.update_category_budget(scope, budget, params)
      end

    case result do
      {:ok, _budget} ->
        {:noreply,
         socket
         |> put_flash(:info, "Category ceiling saved.")
         |> assign_month(socket.assigns.month_start)
         |> reset_budget_form()}

      {:error, changeset} ->
        {:noreply, assign(socket, :budget_form, to_form(changeset))}
    end
  end

  def handle_event("edit_budget", %{"id" => id}, socket) do
    budget = Budgets.get_category_budget!(socket.assigns.current_scope, id)

    {:noreply,
     socket
     |> assign(:editing_budget, budget)
     |> assign(:budget_form, budget |> Budgets.change_category_budget() |> to_form())}
  end

  def handle_event("cancel_edit_budget", _params, socket),
    do: {:noreply, reset_budget_form(socket)}

  def handle_event("delete_budget", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope
    budget = Budgets.get_category_budget!(scope, id)
    {:ok, _deleted} = Budgets.delete_category_budget(scope, budget)

    socket =
      socket
      |> assign_month(socket.assigns.month_start)
      |> maybe_reset_deleted_budget(id)
      |> put_flash(:info, "Category ceiling deleted.")

    {:noreply, socket}
  end

  defp assign_month(socket, month_start) do
    scope = socket.assigns.current_scope
    overview = Budgets.overview(scope, month_start)

    socket
    |> assign(:month_start, month_start)
    |> assign(:month_label, Calendar.strftime(month_start, "%B %Y"))
    |> assign(:is_current_month, month_start == Date.beginning_of_month(Date.utc_today()))
    |> assign(:prev_month, Spending.month_param(Spending.shift_month(month_start, -1)))
    |> assign(:next_month, Spending.month_param(Spending.shift_month(month_start, 1)))
    |> assign(:overview, overview)
    |> assign(:categories, Accounting.list_categories(scope))
  end

  defp reset_plan_form(socket) do
    changeset = Budgets.change_spending_plan(socket.assigns.overview.plan)
    assign_plan_form(socket, changeset)
  end

  defp assign_plan_form(socket, changeset, opts \\ []) do
    socket
    |> assign(:plan_form, to_form(changeset, opts))
    |> assign(:plan_remainder_hint, plan_remainder_hint(changeset))
  end

  defp reset_budget_form(socket) do
    socket
    |> assign(:editing_budget, nil)
    |> assign(:budget_form, %CategoryBudget{} |> Budgets.change_category_budget() |> to_form())
  end

  defp maybe_reset_deleted_budget(socket, id) do
    if socket.assigns.editing_budget && to_string(socket.assigns.editing_budget.id) == id,
      do: reset_budget_form(socket),
      else: socket
  end

  defp plan_remainder_hint(%{valid?: true} = changeset) do
    savings = Changeset.get_field(changeset, :savings_target_pct)
    wants = Changeset.get_field(changeset, :wants_limit_pct)

    if is_integer(savings) and is_integer(wants) and savings + wants <= 100 do
      "Leaves #{100 - savings - wants}% of disposable income for needs and buffer."
    end
  end

  defp plan_remainder_hint(_changeset), do: nil

  defp rate_label(nil), do: "—"
  defp rate_label(rate), do: "#{round(rate * 100)}%"

  defp savings_status_label(:on_track), do: "On track"
  defp savings_status_label(:behind), do: "Behind"

  defp left_to_spend_value(%{remaining_to_spend_cents: remaining, currency: currency})
       when is_integer(remaining),
       do: fmt_cents(remaining, currency)

  defp left_to_spend_value(%{has_income: true, disposable_cents: disposable, currency: currency}),
    do: fmt_cents(disposable, currency)

  defp left_to_spend_value(_month), do: "—"

  defp left_to_spend_meta(
         %{remaining_to_spend_cents: remaining, currency: currency},
         ytd,
         year,
         _plan_target_pct
       )
       when is_integer(remaining) do
    ytd_note = ytd_spendable_note(ytd, year, currency)

    "#{if remaining < 0, do: "Over spendable target", else: "Before savings target"} · #{ytd_note}"
  end

  defp left_to_spend_meta(%{currency: currency}, ytd, year, plan_target_pct)
       when is_integer(plan_target_pct) do
    if is_integer(ytd.remaining_to_spend_cents) do
      "Needs positive disposable income · #{ytd_spendable_note(ytd, year, currency)}"
    else
      "Needs positive disposable income"
    end
  end

  defp left_to_spend_meta(_month, _ytd, _year, _plan_target_pct),
    do: "Set a savings target to see spendable room"

  defp ytd_spendable_note(ytd, year, currency) do
    if is_integer(ytd.remaining_to_spend_cents),
      do: "#{year} YTD: #{fmt_cents(ytd.remaining_to_spend_cents, currency)}",
      else: "#{year} YTD: —"
  end

  defp wants_headline(%{wants_share: share}) when is_float(share), do: rate_label(share)

  defp wants_headline(%{ordinary_wants_pct: pct}) when is_float(pct), do: "#{round(pct)}%"

  defp wants_headline(_month), do: "—"

  defp wants_sublabel(%{wants_limit_pct: limit_pct, wants_status: status}, ytd, year)
       when is_integer(limit_pct) do
    label = if status == :over, do: "Over #{limit_pct}% limit", else: "Limit #{limit_pct}%"
    "#{label} · #{year} YTD: #{rate_label(ytd.wants_share)}"
  end

  defp wants_sublabel(%{wants_share: share}, ytd, year) when is_float(share) do
    "of disposable · #{year} YTD: #{rate_label(ytd.wants_share)}"
  end

  defp wants_sublabel(%{ordinary_wants_pct: pct}, _ytd, _year) when is_float(pct) do
    "of ordinary spending"
  end

  defp wants_sublabel(_month, _ytd, _year), do: "No ordinary spending yet"

  defp ceiling_period_label("monthly", _year), do: "Monthly"
  defp ceiling_period_label("annual", year), do: "Annual · #{year} YTD"

  defp remaining_label(remaining, currency) when remaining < 0,
    do: "#{fmt_cents(abs(remaining), currency)} over"

  defp remaining_label(remaining, currency),
    do: "#{fmt_cents(remaining, currency)} left"
end
