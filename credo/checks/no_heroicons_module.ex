defmodule ZaimuTomo.Credo.Check.NoHeroiconsModule do
  @moduledoc """
  Forbids calling `Heroicons` modules directly in `lib/`. Render icons with
  `CoreComponents.icon/1` (`<.icon name="hero-..." />`) instead.
  """

  use Credo.Check,
    id: "ZT002",
    base_priority: :high,
    category: :warning,
    explanations: [
      check: """
      Render icons with the `<.icon>` component from `CoreComponents` rather
      than calling `Heroicons` modules directly.
      """
    ]

  @impl true
  def run(%SourceFile{filename: filename} = source_file, params) do
    if String.starts_with?(filename, "lib/") do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    else
      []
    end
  end

  defp traverse({{:., meta, [{:__aliases__, _, [:Heroicons | _]}, _]}, _, _} = ast, issues, ctx) do
    {ast, [issue_for(ctx, meta[:line], "Heroicons") | issues]}
  end

  defp traverse({:alias, meta, [{:__aliases__, _, [:Heroicons | _]} | _]} = ast, issues, ctx) do
    {ast, [issue_for(ctx, meta[:line], "Heroicons") | issues]}
  end

  defp traverse({:import, meta, [{:__aliases__, _, [:Heroicons | _]} | _]} = ast, issues, ctx) do
    {ast, [issue_for(ctx, meta[:line], "Heroicons") | issues]}
  end

  defp traverse(ast, issues, _ctx), do: {ast, issues}

  defp issue_for(issue_meta, line_no, trigger) do
    format_issue(
      issue_meta,
      message: "Use the `<.icon>` component instead of `Heroicons` modules.",
      trigger: trigger,
      line_no: line_no
    )
  end
end
