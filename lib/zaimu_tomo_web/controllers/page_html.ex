defmodule ZaimuTomoWeb.PageHTML do
  @moduledoc false
  use ZaimuTomoWeb, :html

  embed_templates "page_html/*"

  # ── Sparkline SVG ─────────────────────────────────────────────────────────

  attr :values, :list, required: true
  attr :w, :integer, default: 800
  attr :h, :integer, default: 56

  def sparkline(assigns) do
    values = assigns.values
    w = assigns.w * 1.0
    h = assigns.h * 1.0
    min_v = Enum.min(values) * 1.0
    max_v = Enum.max(values) * 1.0
    range = max(max_v - min_v, 1.0)
    n = length(values) - 1
    step_x = w / n

    pts =
      values
      |> Enum.with_index()
      |> Enum.map(fn {v, i} ->
        x = Float.round(i * step_x, 1)
        y = Float.round(h - (v * 1.0 - min_v) / range * (h - 6) - 3, 1)
        {x, y}
      end)

    d_path =
      Enum.map_join(pts, " ", fn {{x, y}, i} ->
        "#{if i == 0, do: "M", else: "L"}#{x} #{y}"
      end)

    {last_x, last_y} = List.last(pts)
    d_area = "#{d_path} L #{trunc(w)} #{trunc(h)} L 0 #{trunc(h)} Z"

    assigns =
      assign(assigns,
        d_path: d_path,
        d_area: d_area,
        last_x: last_x,
        last_y: last_y
      )

    ~H"""
    <svg class="spark" viewBox={"0 0 #{@w} #{@h}"} preserveAspectRatio="none">
      <defs>
        <linearGradient id="sparkfill" x1="0" x2="0" y1="0" y2="1">
          <stop offset="0%" stop-color="oklch(0.45 0.08 155)" stop-opacity="0.16" />
          <stop offset="100%" stop-color="oklch(0.45 0.08 155)" stop-opacity="0" />
        </linearGradient>
      </defs>
      <path d={@d_area} fill="url(#sparkfill)" />
      <path d={@d_path} fill="none" stroke="oklch(0.45 0.08 155)" stroke-width="1.5" />
      <circle cx={@last_x} cy={@last_y} r="3" fill="oklch(0.45 0.08 155)" />
      <circle cx={@last_x} cy={@last_y} r="6" fill="oklch(0.45 0.08 155)" opacity="0.18" />
    </svg>
    """
  end

  # ── Net worth ─────────────────────────────────────────────────────────────

  @doc "Totals in other currencies, as \"EUR 1.00, GBP 2.00 and USD 3.00\"."
  attr :totals, :list, required: true

  def currency_list(assigns) do
    ~H"{currency_list_html(@totals)}"
  end

  # One fragment, so no template whitespace lands before a separator.
  defp currency_list_html(totals) do
    count = length(totals)

    totals
    |> Enum.with_index()
    |> Enum.map(fn {total, index} ->
      [
        list_separator(index, count),
        ~s(<b id="dashboard-net-worth-),
        Phoenix.HTML.html_escape(total.currency) |> Phoenix.HTML.safe_to_string(),
        ~s(">),
        Phoenix.HTML.html_escape(fmt_cents(total.total_cents, total.currency))
        |> Phoenix.HTML.safe_to_string(),
        "</b>"
      ]
    end)
    |> then(&{:safe, &1})
  end

  defp list_separator(0, _count), do: ""
  defp list_separator(index, count) when index == count - 1, do: " and "
  defp list_separator(_index, _count), do: ", "

  @doc "How much of the month is left after today, for the month-so-far card."
  def days_to_go(0), do: "on the month's last day"
  def days_to_go(1), do: "with 1 day to go"
  def days_to_go(days), do: "with #{days} days to go"

  # ── Disposable income rows ────────────────────────────────────────────────

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :field, :atom, required: true
  attr :month, :map, required: true
  attr :ytd, :map, required: true
  attr :sign, :integer, default: 1, doc: "-1 shows the amount as a deduction"
  attr :total, :boolean, default: false

  def disposable_row(assigns) do
    ~H"""
    <div class={["budget-row disposable-row", @total && "total"]} id={@id}>
      <div class="name">{@label}</div>
      <div class="num">{fmt_cents(@sign * Map.fetch!(@month, @field), @month.currency)}</div>
      <div class="num">{fmt_cents(@sign * Map.fetch!(@ytd, @field), @ytd.currency)}</div>
    </div>
    """
  end

  def savings_rate(nil), do: "—"
  def savings_rate(rate), do: "#{round(rate * 100)}%"

  # ── Donut chart SVG ───────────────────────────────────────────────────────

  attr :segments, :list, required: true
  attr :size, :integer, default: 160

  def donut_chart(assigns) do
    size = assigns.size * 1.0
    r = size / 2 - 12
    cx = size / 2
    cy = size / 2
    circumference = 2 * :math.pi() * r
    total = assigns.segments |> Enum.map(& &1.value) |> Enum.sum() |> max(1)

    {arcs, _offset} =
      Enum.reduce(assigns.segments, {[], 0.0}, fn seg, {acc, off} ->
        len = Float.round(seg.value / total * circumference, 2)

        arc = %{
          color: seg.color,
          len: len,
          gap: Float.round(circumference - len, 2),
          offset: Float.round(-off, 2)
        }

        {acc ++ [arc], off + len}
      end)

    assigns = assign(assigns, arcs: arcs, r: r, cx: cx, cy: cy, size: size)

    ~H"""
    <svg viewBox={"0 0 #{trunc(@size)} #{trunc(@size)}"}>
      <circle
        :for={arc <- @arcs}
        cx={@cx}
        cy={@cy}
        r={@r}
        fill="none"
        stroke={arc.color}
        stroke-width="14"
        stroke-dasharray={"#{arc.len} #{arc.gap}"}
        stroke-dashoffset={arc.offset}
      />
    </svg>
    """
  end
end
