defmodule ZaimuTomo.Credo.Check.NoLegacyHttpClient do
  @moduledoc """
  Forbids legacy HTTP clients (`HTTPoison`, `Tesla`, `:httpc`) in application
  code under `lib/`. Use `:req` (`Req`) instead.
  """

  use Credo.Check,
    id: "ZT001",
    base_priority: :high,
    category: :warning,
    explanations: [
      check: """
      ZaimuTomo standardizes on `Req` for HTTP requests. Avoid `HTTPoison`,
      `Tesla`, and `:httpc` in `lib/`.
      """
    ]

  @forbidden_modules [[:HTTPoison], [:Tesla]]
  @forbidden_erlang_mods [:httpc]

  @impl true
  def run(%SourceFile{filename: filename} = source_file, params) do
    if String.starts_with?(filename, "lib/") do
      issue_meta = IssueMeta.for(source_file, params)
      Credo.Code.prewalk(source_file, &traverse(&1, &2, issue_meta))
    else
      []
    end
  end

  defp traverse({{:., meta, [{:__aliases__, _, [root | _]}, _fun]}, _, _} = ast, issues, meta_ctx)
       when [root] in @forbidden_modules do
    {ast, [issue_for(meta_ctx, meta[:line], inspect(root)) | issues]}
  end

  defp traverse({{:., meta, [mod, _fun]}, _, _} = ast, issues, meta_ctx)
       when mod in @forbidden_erlang_mods do
    {ast, [issue_for(meta_ctx, meta[:line], inspect(mod)) | issues]}
  end

  defp traverse({:alias, meta, [{:__aliases__, _, [root | _]} | _]} = ast, issues, meta_ctx)
       when [root] in @forbidden_modules do
    {ast, [issue_for(meta_ctx, meta[:line], inspect(root)) | issues]}
  end

  defp traverse(ast, issues, _meta_ctx), do: {ast, issues}

  defp issue_for(issue_meta, line_no, trigger) do
    format_issue(
      issue_meta,
      message: "Use `Req` for HTTP requests instead of `#{trigger}`.",
      trigger: trigger,
      line_no: line_no
    )
  end
end
