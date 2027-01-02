defmodule ZaimuTomoWeb.ZaimuComponents do
  @moduledoc """
  Shared presentational components for the ZaimuTomo UI.
  """
  use Phoenix.Component
  use ZaimuTomoWeb, :verified_routes

  alias ZaimuTomo.DocumentProcessing.ErrorClassification
  alias ZaimuTomo.DocumentProcessing.Run
  alias ZaimuTomo.FinancialAccounts.FinancialAccount

  # ── Number formatting ──────────────────────────────────────────────────────

  def fmt(nil), do: "—"

  def fmt(n) when is_number(n) do
    cents = round(n * 100)
    euros = div(abs(cents), 100)
    frac = rem(abs(cents), 100)
    sign = if n < 0, do: "−", else: ""
    "€#{sign}#{fmt_integer(euros)}.#{String.pad_leading(Integer.to_string(frac), 2, "0")}"
  end

  def fmt_cents(nil, _currency), do: "—"

  def fmt_cents(cents, currency) when is_integer(cents) do
    units = div(abs(cents), 100)
    fraction = rem(abs(cents), 100)
    sign = if cents < 0, do: "−", else: ""

    "#{currency} #{sign}#{fmt_integer(units)}.#{String.pad_leading(Integer.to_string(fraction), 2, "0")}"
  end

  def fmt_cents_delta(cents) when is_integer(cents) do
    units = div(abs(cents), 100)
    fraction = rem(abs(cents), 100)
    sign = if cents < 0, do: "−", else: "+"

    "#{sign}#{fmt_integer(units)}.#{String.pad_leading(Integer.to_string(fraction), 2, "0")}"
  end

  def fmt_num(n) when is_number(n) do
    cents = round(n * 100)
    abs_cents = abs(cents)
    euros = div(abs_cents, 100)
    frac = rem(abs_cents, 100)
    sign = if n < 0, do: "−", else: "+"
    "#{sign}#{fmt_integer(euros)}.#{String.pad_leading(Integer.to_string(frac), 2, "0")}"
  end

  defp fmt_integer(n) do
    n
    |> Integer.to_string()
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.chunk_every(3)
    |> Enum.join(",")
    |> String.reverse()
  end

  @account_types FinancialAccount.account_types()

  @doc """
  Reads an account type as words: `:credit_card` is "Credit card". `:current`
  alone reads as a time, so it is "Current account".
  """
  def account_type_label(:current), do: "Current account"

  def account_type_label(type) when type in @account_types do
    type |> FinancialAccount.type_label() |> String.capitalize()
  end

  # ── Status pill ────────────────────────────────────────────────────────────

  attr :status, :string, required: true
  attr :run, Run, default: nil, doc: "the live OCR run; a retrying one reads Retrying"

  def status_pill(assigns) do
    ~H"""
    <%= case @status do %>
      <% "processing" -> %>
        <span class="pill processing"><span class="pulse"></span>{processing_label(@run)}</span>
      <% "review" -> %>
        <span class="pill review"><span class="pulse"></span>Needs review</span>
      <% "posted" -> %>
        <span class="pill posted">Posted</span>
      <% "ready" -> %>
        <span class="pill posted">Read</span>
      <% "verified" -> %>
        <span class="pill verified">Verified</span>
      <% "confirmed" -> %>
        <span class="pill posted">Confirmed</span>
      <% "failed" -> %>
        <span class="pill failed">Failed</span>
      <% "stalled" -> %>
        <span class="pill">Processing stalled</span>
      <% "rejected" -> %>
        <span class="pill failed">Rejected</span>
      <% other -> %>
        <span class="pill">{other}</span>
    <% end %>
    """
  end

  defp processing_label(run),
    do: if(run && Run.retrying?(run), do: "Retrying", else: "Processing")

  @doc """
  One line on a retrying run for a processing description, such as
  "Attempt 2 of 5 · last try: the OCR service timed out · next try in under a
  minute". Returns nil when there is no run or it is not a retry.
  """
  @spec retry_note(Run.t() | nil, DateTime.t()) :: String.t() | nil
  def retry_note(run, now \\ DateTime.utc_now())
  def retry_note(nil, _now), do: nil

  def retry_note(%Run{} = run, now) do
    if Run.retrying?(run),
      do: run |> retry_parts(now) |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
  end

  defp retry_parts(%Run{trigger: :manual_retry, last_error: nil} = run, _now),
    do: ["Retrying after a failed run", "attempt #{run.attempt} of #{run.max_attempts}"]

  defp retry_parts(%Run{} = run, now) do
    [
      "Attempt #{run.attempt} of #{run.max_attempts}",
      run.last_error && "last try: #{ErrorClassification.describe(run.last_error)}",
      run.next_attempt_at && next_try(DateTime.diff(run.next_attempt_at, now))
    ]
  end

  defp next_try(seconds) when seconds < 60, do: "next try in under a minute"
  defp next_try(seconds), do: "next try in #{div(seconds + 59, 60)} min"

  # ── Processing hero ────────────────────────────────────────────────────────

  attr :documents, :list, required: true

  def processing_hero(assigns) do
    ~H"""
    <div :if={@documents != []} class="processing-hero">
      <div>
        <div style="display:flex;align-items:center;gap:10px;font-size:13.5px;font-weight:500">
          <span class="spinner"></span>
          Reading <span class="mono">{List.first(@documents).filename}</span>
          · OCR + extraction
          <span :if={length(@documents) > 1} class="muted">
            + {length(@documents) - 1} more
          </span>
        </div>
        <div class="muted" style="font-size:12px;margin-top:2px">
          Async pipeline · usually <code class="mono">~30s</code>
        </div>
        <div class="progress">
          <div class="progress-fill"></div>
        </div>
      </div>
    </div>
    """
  end

  # ── Monthly spending bar chart ─────────────────────────────────────────────

  attr :months, :list, required: true
  attr :currency, :string, required: true
  attr :partial_last, :boolean, default: false, doc: "the last month is still under way"

  def month_bar_chart(assigns) do
    values = Enum.map(assigns.months, &max(&1.value, 0))
    max_value = values |> Enum.max(fn -> 1 end) |> max(1)
    month_count = length(assigns.months)
    highest_index = Enum.find_index(values, &(&1 == max_value))
    # "Highest" only says something when at least two months have spending.
    callout? = Enum.count(values, &(&1 > 0)) >= 2
    # Leave room above the tallest bar for its callout.
    axis_max = if callout?, do: round(max_value * 1.3), else: max_value

    bars =
      assigns.months
      |> Enum.with_index()
      |> Enum.map(fn {month, index} ->
        exact_value = fmt_cents(month.value, assigns.currency)
        partial? = assigns.partial_last and index == month_count - 1

        Map.merge(month, %{
          center: Float.round((index + 0.5) / month_count * 100, 2),
          width: Float.round(0.6 / month_count * 100, 2),
          height: Float.round(max(month.value, 0) / axis_max * 84, 2),
          highest?: callout? and index == highest_index,
          partial?: partial?,
          exact_value: exact_value,
          accessible_label:
            Enum.join(
              [
                "#{month.full_label}: #{exact_value}",
                partial? && "so far",
                (callout? and index == highest_index) && "highest month"
              ]
              |> Enum.filter(& &1),
              ", "
            )
        })
      end)

    axis_ticks =
      for step <- 0..3 do
        %{
          y: Float.round(8.0 + step * 28, 2),
          compact_value: compact_cents(round(axis_max * (3 - step) / 3))
        }
      end

    assigns = assign(assigns, bars: bars, axis_ticks: axis_ticks, month_count: month_count)

    ~H"""
    <div
      class="line-chart month-bar-chart"
      id="spending-month-chart"
      role="group"
      aria-label="Monthly spending year to date"
    >
      <div class="line-axis" aria-hidden="true">
        <%= for tick <- @axis_ticks do %>
          <span class="line-axis-label" style={"top:#{tick.y}%"}>
            <span class="line-axis-currency">{@currency}</span> {tick.compact_value}
          </span>
        <% end %>
      </div>
      <div class="line-plot">
        <svg
          class="line-plot-svg"
          viewBox="0 0 100 100"
          preserveAspectRatio="none"
          aria-hidden="true"
        >
          <%= for tick <- @axis_ticks do %>
            <line
              class="line-grid"
              x1="0"
              y1={tick.y}
              x2="100"
              y2={tick.y}
              vector-effect="non-scaling-stroke"
            />
          <% end %>
        </svg>
        <%= for bar <- @bars do %>
          <span
            class={["bar-point", bar.highest? && "bar-highest", bar.partial? && "bar-partial"]}
            style={"left:#{bar.center}%;width:min(#{bar.width}%,56px);height:#{bar.height}%"}
            role="img"
            tabindex="0"
            aria-label={bar.accessible_label}
          >
            <span :if={bar.highest?} class="bar-callout" aria-hidden="true">
              Highest · {bar.label}<strong>{bar.exact_value}</strong>
            </span>
            <span class="line-tooltip" role="tooltip">
              {bar.full_label} · <strong>{bar.exact_value}</strong>{if bar.partial?,
                do: " · so far"}
            </span>
          </span>
        <% end %>
      </div>
      <div
        class="line-labels"
        style={"grid-template-columns:repeat(#{@month_count},minmax(0,1fr))"}
        aria-hidden="true"
      >
        <span :for={bar <- @bars} class="line-label">{bar.label}</span>
      </div>
    </div>
    """
  end

  # ── Multi-account balance trend chart ──────────────────────────────────────

  attr :series, :list, required: true
  attr :chart_id, :string, required: true
  attr :currency, :string, required: true
  attr :period, Date.Range, required: true, doc: "the days the x axis spans"

  def balance_trend_chart(assigns) do
    values =
      for account_series <- assigns.series,
          point <- account_series.points,
          is_integer(point.value),
          do: point.value

    min_value = values |> Enum.min(fn -> 0 end) |> min(0)
    max_value = values |> Enum.max(fn -> 0 end) |> max(0)
    value_range = max(max_value - min_value, 1)
    axis_range = max_value - min_value
    month_starts = Enum.filter(assigns.period, &(&1.day == 1))

    axis_ticks =
      for step <- 0..3 do
        value = round(max_value - axis_range * step / 3)

        %{
          y: Float.round(8.0 + step * 28, 2),
          compact_value: compact_cents(value)
        }
      end

    chart_config = %{
      currency: assigns.currency,
      min_value: min_value,
      period: assigns.period,
      value_range: value_range
    }

    chart_series =
      Enum.map(assigns.series, fn account_series ->
        series_config = Map.put(chart_config, :kind, Map.get(account_series, :kind, :account))

        chart_points =
          Enum.map(account_series.points, &chart_point(&1, account_series.name, series_config))

        total? = series_config.kind == :total

        # A dot marks where the balance changes and the first and last
        # snapshot of each month; other repeats stay on the line undotted.
        points = account_series.points

        dots =
          [[nil | points], points, Enum.drop(points, 1) ++ [nil], chart_points]
          |> Enum.zip()
          |> Enum.filter(fn {previous, point, next, _chart_point} ->
            dot?(previous, point, next)
          end)
          |> Enum.map(&elem(&1, 3))

        %{
          account_id: account_series.account_id,
          name: account_series.name,
          color: account_series.color,
          total?: total?,
          dots: dots,
          line: line_points(chart_points, total?),
          last_point: List.last(chart_points)
        }
      end)

    assigns =
      assign(assigns,
        axis_ticks: axis_ticks,
        chart_series: chart_series,
        end_labels: end_labels(chart_series),
        month_labels: Enum.map(month_starts, &Calendar.strftime(&1, "%b")),
        point_count: length(month_starts)
      )

    ~H"""
    <div
      class={["line-chart balance-trend-chart", @end_labels != [] && "has-end-labels"]}
      id={@chart_id}
      phx-hook="BalanceTrendTooltip"
      role="group"
      aria-label={"Account balances in #{@currency} for the last year"}
    >
      <div class="line-axis" aria-hidden="true">
        <%= for tick <- @axis_ticks do %>
          <span class="line-axis-label" style={"top:#{tick.y}%"}>
            <span class="line-axis-currency">{@currency}</span> {tick.compact_value}
          </span>
        <% end %>
      </div>
      <div class="line-plot">
        <svg
          class="line-plot-svg"
          viewBox="0 0 100 100"
          preserveAspectRatio="none"
          aria-hidden="true"
        >
          <%= for tick <- @axis_ticks do %>
            <line
              class="line-grid"
              x1="0"
              y1={tick.y}
              x2="100"
              y2={tick.y}
              vector-effect="non-scaling-stroke"
            />
          <% end %>
          <%= for account_series <- @chart_series, account_series.line do %>
            <polyline
              class={["balance-trend-line", account_series.total? && "balance-trend-total"]}
              points={account_series.line}
              stroke={account_series.color}
              data-account-series={account_series.account_id}
              vector-effect="non-scaling-stroke"
            />
          <% end %>
        </svg>
        <%= for account_series <- @chart_series, point <- account_series.dots do %>
          <span
            class={[
              "line-point",
              "balance-trend-point",
              point.tooltip_below && "tooltip-below",
              point.tooltip_edge_class
            ]}
            style={"left:#{point.x}%;top:#{point.y}%;--series-color:#{account_series.color}"}
            role="img"
            tabindex="0"
            aria-label={point.accessible_label}
            data-account-series={account_series.account_id}
          >
            <span class="line-dot" aria-hidden="true"></span>
            <span class="line-tooltip" role="tooltip">
              {account_series.name} · <strong>{point.exact_value}</strong>
              <span class="muted"> · {point.date_prefix} {point.date_label}</span>
            </span>
          </span>
        <% end %>
        <span
          :for={label <- @end_labels}
          class={["line-end-label", label.total? && "line-end-label-total"]}
          style={"left:#{label.x}%;top:#{label.y}%;color:#{label.color}"}
          aria-hidden="true"
        >
          {label.name}
        </span>
      </div>
      <div
        class="line-labels"
        style={"grid-template-columns:repeat(#{@point_count},minmax(0,1fr))"}
        aria-hidden="true"
      >
        <span :for={label <- @month_labels} class="line-label">{label}</span>
      </div>
    </div>
    """
  end

  # Percent of the plot height between two end labels, so they never overlap.
  @end_label_gap 9.0

  # One label per line when lines share a chart, just right of its last
  # point. Labels that would overlap move down, then back up from the bottom;
  # when they cannot all fit the height, the chart goes without them.
  defp end_labels(chart_series) do
    labels =
      for %{last_point: %{x: x, y: y}} = series <- chart_series do
        %{name: series.name, color: series.color, total?: series.total?, x: x, y: y}
      end

    if length(labels) in 2..max_end_labels()//1, do: spread_labels(labels), else: []
  end

  defp max_end_labels, do: trunc(100 / @end_label_gap) + 1

  defp spread_labels(labels) do
    labels
    |> Enum.sort_by(& &1.y)
    |> Enum.scan(fn label, above -> %{label | y: max(label.y, above.y + @end_label_gap)} end)
    |> Enum.reverse()
    |> then(fn [bottom | rest] -> [%{bottom | y: min(bottom.y, 100.0)} | rest] end)
    |> Enum.scan(fn label, below -> %{label | y: min(label.y, below.y - @end_label_gap)} end)
    |> Enum.reverse()
    |> Enum.map(&%{&1 | y: Float.round(&1.y, 2)})
  end

  defp chart_point(%{date: date, value: value}, account_name, config) do
    x = (Date.diff(date, config.period.first) + 0.5) / Enum.count(config.period) * 100
    y = 92 - (value - config.min_value) / config.value_range * 84
    exact_value = fmt_cents(value, config.currency)
    date_prefix = if config.kind == :total, do: "as of", else: "recorded"
    date_label = Calendar.strftime(date, "%-d %b %Y")

    %{
      x: Float.round(x, 2),
      y: Float.round(y, 2),
      tooltip_below: y < 28,
      exact_value: exact_value,
      date_label: date_label,
      date_prefix: date_prefix,
      tooltip_edge_class: if(x < 50, do: "tooltip-edge-start", else: "tooltip-edge-end"),
      accessible_label: "#{account_name}: #{exact_value}, #{date_prefix} #{date_label}"
    }
  end

  defp dot?(nil, _point, _next), do: true
  defp dot?(_previous, _point, nil), do: true

  defp dot?(previous, point, next) do
    previous.value != point.value or not same_month?(previous, point) or
      not same_month?(point, next)
  end

  defp same_month?(a, b), do: {a.date.year, a.date.month} == {b.date.year, b.date.month}

  defp line_points(points, _total?) when length(points) < 2, do: nil

  # A total holds its value until the next change, so it is drawn as steps;
  # an account line connects its recorded points directly.
  defp line_points(points, total?) do
    points
    |> Enum.chunk_every(2, 1)
    |> Enum.flat_map(fn
      [from, to] when total? -> [from, %{to | y: from.y}]
      [from | _] -> [from]
    end)
    |> Enum.map_join(" ", &"#{&1.x},#{&1.y}")
  end

  defp compact_cents(cents) do
    absolute_cents = abs(cents)
    sign = if cents < 0, do: "−", else: ""

    cond do
      absolute_cents >= 100_000_000 ->
        "#{sign}#{compact_decimal(absolute_cents / 100_000_000)}m"

      absolute_cents >= 100_000 ->
        "#{sign}#{compact_decimal(absolute_cents / 100_000)}k"

      true ->
        "#{sign}#{fmt_integer(round(absolute_cents / 100))}"
    end
  end

  defp compact_decimal(value) do
    rounded = Float.round(value, 1)

    if rounded == trunc(rounded) do
      Integer.to_string(trunc(rounded))
    else
      :erlang.float_to_binary(rounded, decimals: 1)
    end
  end

  # ── Duplicate invoice candidate ───────────────────────────────────────────

  attr :candidate, :map, required: true
  attr :reason, :atom, default: nil, values: [nil, :same_file, :invoice_number, :same_details]

  def duplicate_candidate(assigns) do
    ~H"""
    <div class="duplicate-candidate">
      <span :if={@reason} class={["duplicate-reason", "duplicate-reason-#{@reason}"]}>
        {duplicate_reason_label(@reason)}
      </span>
      <span class="mono">{@candidate.issuer || "—"}</span>
      <span class="mono dim">
        #{if @candidate.invoice_number in [nil, ""], do: "—", else: @candidate.invoice_number}
      </span>
      <span>
        {if @candidate.date, do: Date.to_iso8601(@candidate.date), else: "—"}
      </span>
      <span class="num">{fmt_cents(@candidate.amount_cents, @candidate.currency)}</span>
      <.link navigate={~p"/journal_entries/#{@candidate}"} class="btn sm">Open entry →</.link>
    </div>
    """
  end

  defp duplicate_reason_label(:same_file), do: "Same file"
  defp duplicate_reason_label(:invoice_number), do: "Same invoice #"
  defp duplicate_reason_label(:same_details), do: "Same details"

  # ── Dashboard activity feed item ───────────────────────────────────────────

  attr :item, :map, required: true

  def feed_item(assigns) do
    assigns =
      assigns
      |> assign_new(:amount, fn -> fmt_cents(assigns.item.amount_cents, assigns.item.currency) end)
      |> assign_new(:ext, fn ->
        assigns.item.filename
        |> Path.extname()
        |> String.trim_leading(".")
        |> String.upcase()
        |> String.slice(0, 3)
        |> case do
          "" -> "DOC"
          ext -> ext
        end
      end)

    ~H"""
    <div class={"feed-item #{@item.status}"} id={"recent-activity-#{@item.id}"}>
      <div class="stat">{@ext}</div>
      <div class="body">
        <div class="title">
          {@item.merchant || if(@item.status == "processing", do: "Scanning…", else: @item.filename)}
          <.status_pill status={@item.status} run={@item.run} />
        </div>
        <div class="desc">
          <%= case @item.status do %>
            <% "processing" -> %>
              {retry_note(@item.run) || "Sent to OCR · extraction in progress"}
            <% "review" -> %>
              <span class="amt">{@amount}</span> · {@item.invoice_no || "—"} · ready to verify
            <% "posted" -> %>
              <span class="amt">{@amount}</span>{if @item.invoice_no,
                do: " · #{@item.invoice_no}",
                else: ""}
            <% "failed" -> %>
              {@item.error || "Processing failed"}
            <% "stalled" -> %>
              Processing stalled · no OCR run is active, open to retry
            <% _ -> %>
              {@amount}
          <% end %>
          · <span class="muted">{@item.filename}</span>
        </div>
      </div>
      <div class="actions">
        <a
          :if={@item.status == "review"}
          class="btn sm primary"
          href={~p"/documents/#{@item.document_id}"}
        >
          Check
        </a>
        <a
          :if={@item.status in ["failed", "stalled"]}
          class="btn sm"
          href={~p"/documents/#{@item.document_id}"}
        >
          View
        </a>
        <time>{ZaimuTomoWeb.Layouts.rel_time(DateTime.to_iso8601(@item.occurred_at))}</time>
      </div>
    </div>
    """
  end

  # ── Auth pages: brand stage ────────────────────────────────────────────────

  # Sample ledger rows that scroll in the auth brand stage.
  @ledger [
    {"11-04", "Migros Zürich", "Groceries", "−84.35"},
    {"11-03", "SBB CFF FFS", "Transport", "−56.00"},
    {"11-01", "Salary · Acme AG", "Income", "+8,450.00"},
    {"10-31", "Swisscom", "Utilities", "−69.90"},
    {"10-30", "Pillar 3a", "Savings", "−588.00"},
    {"10-29", "Coop Pronto", "Groceries", "−23.15"},
    {"10-28", "Helsana", "Insurance", "−412.60"},
    {"10-27", "Interest · ZKB", "Income", "+12.40"},
    {"10-26", "Galaxus", "Household", "−149.00"},
    {"10-25", "Rent · Seefeld", "Housing", "−2,350.00"}
  ]

  # Cycled in the auth stage headline: "Every <word>, accounted for."
  @money_words ~w(franc dollar cent euro rappen yen)

  defp ledger, do: @ledger
  defp money_words, do: @money_words

  @doc "Dark brand panel shown beside the sign-in slip on the auth pages."
  def auth_stage(assigns) do
    ~H"""
    <section class="auth-stage" aria-hidden="true">
      <div class="auth-brand">
        <span class="brand-mark auth-mark">Z</span>
        <span>Zaimutomo</span>
      </div>

      <span class="auth-kanji">財務友</span>

      <h2 class="auth-headline">
        Every
        <span class="money-word">
          <span
            :for={{word, index} <- Enum.with_index(money_words())}
            style={"--i: #{index}"}
          >
            {word},
          </span>
        </span><br /><em>accounted</em> for.
      </h2>

      <div class="auth-tape">
        <ul class="auth-tape-track">
          <li :for={{date, payee, category, amount} <- ledger() ++ ledger()}>
            <span class="faint">{date}</span>
            <span class="payee">{payee}</span>
            <span class="faint">{category}</span>
            <span class={["amount", String.starts_with?(amount, "+") && "positive"]}>
              {amount}
            </span>
          </li>
        </ul>
      </div>

      <p class="auth-caption">Receipts in. Journal entries out. Calm all the way down.</p>
    </section>
    """
  end

  # ── Page header and KPI cards ──────────────────────────────────────────────

  @doc """
  A screen's condensed headline, with an optional subtitle and controls on
  the right (such as a segmented filter).
  """
  attr :id, :string, default: nil
  slot :inner_block, required: true, doc: "the headline"
  slot :subtitle
  slot :actions

  def page_header(assigns) do
    ~H"""
    <header class="page-header" id={@id}>
      <div class="page-header-text">
        <h1 class="view-title">{render_slot(@inner_block)}</h1>
        <p :if={@subtitle != []} class="view-sub">{render_slot(@subtitle)}</p>
      </div>
      <div :if={@actions != []} class="page-header-actions">{render_slot(@actions)}</div>
    </header>
    """
  end

  @doc """
  A summary card: a label, one big value, and one plain sentence about it.
  The top rule's tone says what the number is: `ink` for a fact, `teal` for
  booked or backed data, `amber` for work the user has to do. With
  `navigate`, the whole card is a link.
  """
  attr :id, :string, default: nil
  attr :tone, :string, default: "ink", values: ~w(ink teal amber)
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :navigate, :string, default: nil
  slot :inner_block, doc: "the sentence under the value"

  def kpi_card(assigns) do
    ~H"""
    <.link :if={@navigate} id={@id} navigate={@navigate} class={["kpi-card", "tone-#{@tone}"]}>
      <.kpi_card_body label={@label} value={@value}>{render_slot(@inner_block)}</.kpi_card_body>
    </.link>
    <div :if={!@navigate} id={@id} class={["kpi-card", "tone-#{@tone}"]}>
      <.kpi_card_body label={@label} value={@value}>{render_slot(@inner_block)}</.kpi_card_body>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :string, required: true
  slot :inner_block

  defp kpi_card_body(assigns) do
    ~H"""
    <div class="kpi-label">{@label}</div>
    <div class="kpi-value">{@value}</div>
    <div :if={@inner_block != []} class="kpi-sentence">{render_slot(@inner_block)}</div>
    """
  end
end
