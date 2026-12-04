defmodule ZaimuTomo.Credo.Check.NoRedundantSqlCoalesce do
  @moduledoc """
  Flags raw SQL `fragment("coalesce(...", ...)` calls in `lib/`. Use Ecto's
  built-in `Ecto.Query.API.coalesce/2` instead so types and SQL generation stay
  checked by Ecto.
  """

  use Credo.Check,
    id: "ZT005",
    base_priority: :normal,
    category: :refactor,
    explanations: [
      check: """
      Ecto provides a first-class `coalesce/2` query expression. Avoid raw SQL
      `fragment("coalesce(...", ...)` calls in `lib/`.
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

  defp traverse({:fragment, meta, [sql | _]} = ast, issues, ctx) when is_binary(sql) do
    if Regex.match?(~r/\bcoalesce\s*\(/i, sql) do
      {ast, [issue_for(ctx, meta[:line]) | issues]}
    else
      {ast, issues}
    end
  end

  defp traverse(ast, issues, _ctx), do: {ast, issues}

  defp issue_for(issue_meta, line_no) do
    format_issue(
      issue_meta,
      message: "Use Ecto's built-in `coalesce/2` instead of `fragment(\"coalesce(...)\")`.",
      trigger: "fragment",
      line_no: line_no
    )
  end
end
