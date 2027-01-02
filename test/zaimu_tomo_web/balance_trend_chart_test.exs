defmodule ZaimuTomoWeb.BalanceTrendChartTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ZaimuTomoWeb.ZaimuComponents

  @period Date.range(~D[2025-10-01], ~D[2026-09-30])

  test "places points by date and connects an account's points directly" do
    html =
      render_chart([
        {~D[2025-10-01], 0},
        {~D[2025-10-15], -200},
        {~D[2026-09-30], 300}
      ])

    # 365 days: day 0, day 14 and day 364, each centred in its day.
    assert polyline(html) == ["0.14,58.4", "3.97,92.0", "99.86,8.0"]
    assert length(Regex.scan(~r/class="line-point balance-trend-point/, html)) == 3
    assert html =~ "Everyday: EUR −2.00, recorded 15 Oct 2025"
    assert length(Regex.scan(~r/class="line-label"/, html)) == 12
  end

  test "dots balance changes and each month's first and last snapshot, not other repeats" do
    html =
      render_chart([
        {~D[2025-10-01], 100},
        {~D[2025-10-02], 100},
        {~D[2025-10-03], 200},
        {~D[2025-10-04], 100},
        {~D[2025-10-20], 100},
        {~D[2025-10-31], 100},
        {~D[2025-11-01], 100},
        {~D[2025-11-05], 100},
        {~D[2025-11-20], 100}
      ])

    assert length(polyline(html)) == 9

    assert Regex.scan(~r/aria-label="Everyday: [^"]+, recorded ([^"]+)"/, html,
             capture: :all_but_first
           ) == [
             ["1 Oct 2025"],
             ["3 Oct 2025"],
             ["4 Oct 2025"],
             ["31 Oct 2025"],
             ["1 Nov 2025"],
             ["20 Nov 2025"]
           ]
  end

  test "renders a single right-edge observation without a line and aligns its tooltip leftwards" do
    html = render_chart([{~D[2026-09-30], 300}])

    refute html =~ "<polyline"
    assert html =~ ~s(phx-hook="BalanceTrendTooltip")
    assert html =~ "tooltip-edge-end"
    refute html =~ "tooltip-edge-start"
  end

  test "draws total wealth as steps that hold each value until the next change" do
    html = render_chart([{~D[2025-10-01], 100}, {~D[2026-09-30], 200}], :total)

    assert html =~ "balance-trend-total"
    assert polyline(html) == ["0.14,50.0", "99.86,50.0", "99.86,8.0"]
    assert html =~ "Total wealth: EUR 2.00, as of 30 Sep 2026"
    refute html =~ "recorded"
  end

  test "labels each line at its end, moving labels apart where lines end close together" do
    account = fn id, name, value ->
      %{
        account_id: id,
        name: name,
        color: "var(--ink)",
        points: [%{date: ~D[2025-10-01], value: 0}, %{date: ~D[2026-09-30], value: value}]
      }
    end

    # Ends at y 8.0 (top), 10.52, and 92.0 twice (bottom). Pillar moves down
    # to keep a 9-point gap below Savings; Loan would fall past the plot's
    # bottom, so it stops at 100 and Cash moves up to keep the gap.
    html =
      render_component(&ZaimuComponents.balance_trend_chart/1,
        series: [
          account.(1, "Savings", 1_000),
          account.(2, "Pillar", 970),
          account.(3, "Cash", 0),
          account.(4, "Loan", 0)
        ],
        chart_id: "test-chart",
        currency: "EUR",
        period: @period
      )

    assert Regex.scan(~r/class="line-end-label\s*"[^>]*top:([\d.]+)%[^>]*>\s*(\w+)/, html,
             capture: :all_but_first
           ) == [["8.0", "Savings"], ["17.0", "Pillar"], ["91.0", "Cash"], ["100.0", "Loan"]]
  end

  test "goes without end labels when they cannot all fit the chart's height" do
    series =
      for id <- 1..13 do
        %{
          account_id: id,
          name: "Account #{id}",
          color: "var(--ink)",
          points: [%{date: ~D[2026-09-30], value: 100}]
        }
      end

    html =
      render_component(&ZaimuComponents.balance_trend_chart/1,
        series: series,
        chart_id: "test-chart",
        currency: "EUR",
        period: @period
      )

    refute html =~ "line-end-label"
  end

  test "leaves a single line unlabelled" do
    refute render_chart([{~D[2025-10-01], 0}, {~D[2026-09-30], 300}]) =~ "line-end-label"
  end

  defp polyline(html) do
    [_, coordinates] = Regex.run(~r/<polyline[^>]*points="([^"]+)"/, html)
    String.split(coordinates)
  end

  defp render_chart(points, kind \\ :account) do
    series = %{
      account_id: if(kind == :total, do: "total-EUR", else: 1),
      name: if(kind == :total, do: "Total wealth", else: "Everyday"),
      color: "var(--ink)",
      kind: kind,
      points: Enum.map(points, fn {date, value} -> %{date: date, value: value} end)
    }

    render_component(&ZaimuComponents.balance_trend_chart/1,
      series: [series],
      chart_id: "test-chart",
      currency: "EUR",
      period: @period
    )
  end
end
