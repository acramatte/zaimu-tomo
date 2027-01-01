defmodule ZaimuTomoWeb.SpendingLive.Index do
  use ZaimuTomoWeb, :live_view

  alias ZaimuTomo.Accounting
  alias ZaimuTomo.Budgets
  alias ZaimuTomo.Budgets.CategoryBudget
  alias ZaimuTomoWeb.Spending

  @impl true
  def mount(params, _session, socket) do
    {:ok, apply_month(socket, Spending.selected_month(params))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, apply_month(socket, Spending.selected_month(params))}
  end

  defp apply_month(socket, month_start) do
    scope = socket.assigns.current_scope

    spending = Accounting.monthly_spending(scope, month_start)
    previous_spending = Accounting.monthly_spending(scope, Spending.shift_month(month_start, -1))
    budgets = Budgets.overview(scope, month_start)

    spending_categories =
      spending.categories
      |> Spending.merge_categories(previous_spending.categories)
      |> Spending.display_categories()

    ytd_spending = Spending.monthly_history(scope, month_start, month_start.month)

    socket
    |> assign(:page_title, "Spending history")
    |> assign(:current_path, "/spending")
    |> assign(:month_start, month_start)
    |> assign(:month_label, Calendar.strftime(month_start, "%B %Y"))
    |> assign(
      :previous_month_label,
      Calendar.strftime(Spending.shift_month(month_start, -1), "%B")
    )
    |> assign(:spending, spending)
    |> assign(:previous_spending, previous_spending)
    |> assign(:spending_categories, spending_categories)
    |> assign(:budgets, budgets)
    |> assign(
      :month_pct,
      Spending.month_pct(spending.total_cents, previous_spending.total_cents)
    )
    |> assign(
      :month_comparison_class,
      Spending.month_comparison_class(spending.total_cents, previous_spending.total_cents)
    )
    |> assign(:ytd_spending, ytd_spending)
    |> assign(:ytd_points, Spending.ytd_points(ytd_spending))
    |> assign(:is_current_month, month_start == Date.beginning_of_month(Date.utc_today()))
    |> assign(:current_month_param, Spending.month_param(month_start))
    |> assign(:prev_month, Spending.month_param(Spending.shift_month(month_start, -1)))
    |> assign(:next_month, Spending.month_param(Spending.shift_month(month_start, 1)))
  end

  defp ceiling_for(_budgets, %{synthetic_other: true}), do: nil

  defp ceiling_for(budgets, %{category: category}) do
    Map.get(budgets.category_budgets_by_key, CategoryBudget.normalize_category(category))
  end

  defp ceiling_chip_label(ceiling) do
    suffix = if ceiling.budget.period == "monthly", do: "mo", else: "yr"
    "#{fmt_cents(ceiling.limit_cents, ceiling.currency)}/#{suffix}"
  end

  defp guardrail_note(%{wants_limit_pct: nil}), do: nil

  defp guardrail_note(%{wants_status: :over} = month) do
    over_by = fmt_cents(abs(month.wants_remaining_cents), month.currency)
    "Over #{month.wants_limit_pct}% guardrail by #{over_by}"
  end

  defp guardrail_note(month) do
    "Within #{month.wants_limit_pct}% guardrail"
  end

  defp share_pct(nil), do: "—"
  defp share_pct(pct), do: "#{round(pct)}%"

  @impl true
  def render(assigns) do
    ~H"""
    <h1 class="view-title">Spending <span class="accent">history</span></h1>
    <p class="view-sub">Monthly spending by category, compared with the month before</p>

    <div class="card">
      <div class="month-nav">
        <.link
          patch={~p"/spending?month=#{@prev_month}"}
          class="btn sm ghost"
          aria-label="Previous month"
        >
          ← {Calendar.strftime(Spending.shift_month(@month_start, -1), "%b")}
        </.link>
        <div class="month-nav-label">{@month_label}</div>
        <.link
          :if={!@is_current_month}
          patch={~p"/spending?month=#{@next_month}"}
          class="btn sm ghost"
          aria-label="Next month"
        >
          {Calendar.strftime(Spending.shift_month(@month_start, 1), "%b")} →
        </.link>
        <span :if={@is_current_month} class="btn sm ghost disabled" aria-disabled="true">
          → next
        </span>
      </div>

      <div class="spending-period-summary">
        <div>
          <div class="label">{@month_label} spending</div>
          <div class="spending-period-amount tnum mono">
            {fmt_cents(@spending.total_cents, @spending.currency)}
          </div>
        </div>
        <div class="spending-period-comparison">
          <div class="label">Compared with {@previous_month_label}</div>
          <div class="spending-period-amount tnum mono dim">
            {fmt_cents(@previous_spending.total_cents, @previous_spending.currency)}
          </div>
        </div>
      </div>
      <div class={"budget-bar #{@month_comparison_class}"} style="margin-bottom:14px">
        <div class="fill" style={"width:#{Float.round(@month_pct, 1)}%"}></div>
      </div>

      <div :if={@spending_categories == []} id="spending-empty" class="empty-state">
        <div class="h">No categorized spending in {@month_label}</div>
        <div class="muted">Posted journal entries for this month will appear here.</div>
      </div>
      <div :if={@spending_categories != []} id="spending-categories" style="margin-top:6px">
        <div class="budget-row spending-row spending-row-labels" aria-hidden="true">
          <div class="name">Category</div>
          <div class="num">{Calendar.strftime(@month_start, "%b")}</div>
          <div class="num">{@previous_month_label}</div>
          <div class="num">Change</div>
        </div>
        <%= for cat <- @spending_categories do %>
          <% ceiling = ceiling_for(@budgets, cat) %>
          <div
            class="budget-row spending-row"
            data-category={cat.category}
            data-total-cents={cat.total_cents}
            data-previous-total-cents={cat.previous_total_cents}
            data-delta-cents={cat.delta_cents}
          >
            <div class="name">
              <span class="cat-dot" style={"background:#{cat.color}"}></span>
              {cat.category}
              <span
                :if={ceiling}
                class={["budget-chip", ceiling.bar_class]}
                title={
                  if ceiling.status == :over,
                    do: "Over ceiling (#{fmt_cents(abs(ceiling.remaining_cents), ceiling.currency)})",
                    else: "Budget ceiling"
                }
              >
                {ceiling_chip_label(ceiling)}{if ceiling.status == :over, do: " · over"}
              </span>
            </div>
            <div class="num">{fmt_cents(cat.total_cents, @spending.currency)}</div>
            <div class="num dim">
              {fmt_cents(cat.previous_total_cents, @previous_spending.currency)}
            </div>
            <div class={["num", cat.delta_cents > 0 && "over", cat.delta_cents <= 0 && "dim"]}>
              {fmt_cents_delta(cat.delta_cents)}
            </div>
          </div>
        <% end %>
      </div>
    </div>

    <div
      :if={@budgets.month.other_spending_cents > 0}
      class="card spending-ytd-card"
      id="spending-need-want"
    >
      <div class="card-head">
        <div class="card-title">Needs vs. wants</div>
        <div class="card-meta">
          {@month_label} ordinary spending ·
          <.link navigate={~p"/budgets?month=#{@current_month_param}"} class="muted">
            open budgets →
          </.link>
        </div>
      </div>
      <div class="spending-period-summary">
        <div>
          <div class="label">Needs</div>
          <div class="spending-period-amount tnum mono">
            {fmt_cents(@budgets.month.needs_cents, @budgets.currency)}
            <span class="dim" style="font-size:13px">
              ({share_pct(@budgets.month.ordinary_needs_pct)})
            </span>
          </div>
        </div>
        <div class="spending-period-comparison">
          <div class="label">Wants</div>
          <div class="spending-period-amount tnum mono">
            {fmt_cents(@budgets.month.wants_cents, @budgets.currency)}
            <span class="dim" style="font-size:13px">
              ({share_pct(@budgets.month.ordinary_wants_pct)})
            </span>
          </div>
        </div>
      </div>
      <.allocation_bar period={@budgets.month} mode={:ordinary} />
      <p
        :if={guardrail_note(@budgets.month)}
        class={["budget-form-hint", @budgets.month.wants_status == :over && "over"]}
      >
        {guardrail_note(@budgets.month)}
      </p>
    </div>

    <div class="card spending-ytd-card">
      <div class="card-head">
        <div class="card-title">{@month_start.year} year to date</div>
        <div class="card-meta">monthly spending through {@month_label}</div>
      </div>
      <div
        :if={Enum.all?(@ytd_spending, &(&1.total_cents == 0))}
        id="ytd-empty"
        class="empty-state"
      >
        <div class="h">No spending recorded yet</div>
        <div class="muted">Posted journal entries will build this trend over time.</div>
      </div>
      <div :if={!Enum.all?(@ytd_spending, &(&1.total_cents == 0))} id="ytd-chart">
        <.line_chart months={@ytd_points} currency={@spending.currency} />
      </div>
    </div>
    """
  end
end
