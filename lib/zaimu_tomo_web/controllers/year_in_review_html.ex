defmodule ZaimuTomoWeb.YearInReviewHTML do
  use ZaimuTomoWeb, :html

  embed_templates "year_in_review_html/*"

  defp month(number), do: Calendar.strftime(Date.new!(2000, number, 1), "%B")

  defp greeting(name) do
    case String.split(name || "") do
      [first | _] -> "#{first}, this was"
      [] -> "This was"
    end
  end

  defp trend(points) do
    {min, max} = Enum.min_max_by(points, & &1.value)
    start = hd(points).date
    days = Date.diff(List.last(points).date, start)

    Enum.map(points, fn point ->
      x = 6 + round(408 * Date.diff(point.date, start) / days)

      y =
        if max.value == min.value,
          do: 120,
          else: 219 - round(199 * (point.value - min.value) / (max.value - min.value))

      {x, y}
    end)
  end

  defp ridge(months) do
    highest = Enum.max(months)

    Enum.with_index(months, fn amount, index ->
      {round(900 * index / max(length(months) - 1, 1)), 297 - round(129 * amount / highest)}
    end)
  end

  defp coordinates(points), do: Enum.map_join(points, " ", fn {x, y} -> "#{x},#{y}" end)
end
