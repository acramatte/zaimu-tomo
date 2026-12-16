defmodule ZaimuTomo.PrGate.DiffAssembler do
  @moduledoc """
  Priority-ordered diff assembler with explicit completeness accounting.

  Orders sections by risk (`prod -> test_infra/tests -> mix.lock delta -> docs`),
  reserves budget for truncation markers, and reports omitted/clipped files.
  """

  alias ZaimuTomo.PrGate.DependencyDiff

  @default_max_diff_chars 32_000
  @min_clipped_section_chars 120

  @doc "Returns the default diff budget shared across collectors and JevClient."
  @spec default_max_diff_chars() :: pos_integer()
  def default_max_diff_chars, do: @default_max_diff_chars

  @doc "Assembles a priority-ordered, bounded diff from normalized files and zone classifications."
  @spec assemble_diff([map()], map(), pos_integer()) :: map()
  def assemble_diff(files, zones_by_file, max_chars \\ @default_max_diff_chars)
      when is_list(files) and is_map(zones_by_file) do
    sections =
      files
      |> Enum.sort_by(&{zone_priority(&1.path, zones_by_file[&1.path]), &1.path})
      |> Enum.map(&to_section/1)

    missing = for %{kind: :missing_patch, path: p} <- sections, do: p
    renderable = Enum.filter(sections, &(&1.kind in [:include, :lock_summary]))
    full_body = Enum.map_join(renderable, "\n", & &1.text)
    orig_chars = String.length(full_body)

    if orig_chars <= max_chars do
      body =
        if(missing == [],
          do: full_body,
          else: truncate_with_marker(full_body, max_chars, missing)
        )

      build_result(body, missing == [], Enum.map(renderable, & &1.path), missing, orig_chars)
    else
      pack_truncated(renderable, missing, orig_chars, max_chars)
    end
  end

  @doc "Truncates raw text cleanly while preserving a visible truncation marker."
  @spec truncate_with_marker(String.t(), pos_integer(), [String.t()]) :: String.t()
  def truncate_with_marker(text, max_chars, omitted \\ ["diff"]) when is_binary(text) do
    if String.length(text) <= max_chars and omitted == [] do
      text
    else
      marker = build_marker(omitted)
      String.slice(text, 0, max(max_chars - String.length(marker), 0)) <> marker
    end
  end

  defp zone_priority(_path, z) when z in [:test_infra, :tests_only], do: 1
  defp zone_priority("mix.lock", _z), do: 2

  defp zone_priority(_path, z) when z in [:docs_and_meta, :lockfile_only, :release_manifest],
    do: 3

  defp zone_priority(path, _z), do: if(String.starts_with?(path, "test/"), do: 1, else: 0)

  defp to_section(%{binary?: true, path: path}), do: %{path: path, kind: :missing_patch, text: ""}

  defp to_section(%{path: "assets/package-lock.json"}),
    do: %{path: "assets/package-lock.json", kind: :missing_patch, text: ""}

  defp to_section(%{path: "mix.lock", patch: patch} = file) do
    case DependencyDiff.summarize_lockfile_patch(patch) do
      "" ->
        patch_section(file)

      summary ->
        %{
          path: "mix.lock",
          kind: :lock_summary,
          text: "--- mix.lock (summarized package version deltas)\n" <> summary
        }
    end
  end

  defp to_section(file), do: patch_section(file)

  defp patch_section(%{path: path, patch: patch}) when is_binary(patch) and patch != "",
    do: %{path: path, kind: :include, text: "--- #{path}\n#{patch}"}

  defp patch_section(f), do: missing_or_empty(f)

  defp missing_or_empty(%{path: path, additions: add, deletions: del}) when add + del > 0,
    do: %{path: path, kind: :missing_patch, text: ""}

  defp missing_or_empty(%{path: path}), do: %{path: path, kind: :empty, text: ""}

  defp pack_truncated(renderable, missing, orig_chars, max_chars) do
    init = %{inc: [], omit: [], chunks: [], used: 0, full?: false}
    acc = Enum.reduce(renderable, init, &greedy_add(&1, &2, max_chars))
    omitted = (Enum.reverse(acc.omit) ++ missing) |> Enum.uniq()
    marker = build_marker(omitted)
    budget = max(max_chars - String.length(marker), 0)
    body = (acc.chunks |> Enum.reverse() |> Enum.join("\n") |> String.slice(0, budget)) <> marker
    build_result(body, false, Enum.reverse(acc.inc), omitted, orig_chars)
  end

  defp build_result(body, complete?, inc, omit, orig_chars) do
    %{
      diff_body: body,
      diff_complete?: complete?,
      diff_truncated?: not complete?,
      diff_included_files: inc,
      diff_omitted_files: omit,
      diff_original_chars: orig_chars,
      diff_sent_chars: String.length(body)
    }
  end

  defp greedy_add(sec, %{full?: true} = acc, _max), do: %{acc | omit: [sec.path | acc.omit]}

  defp greedy_add(%{path: path, text: text}, acc, max_chars) do
    sep = if acc.chunks == [], do: 0, else: 1
    rem_budget = max_chars - 220 - acc.used - sep
    len = String.length(text)

    cond do
      len <= rem_budget ->
        %{acc | inc: [path | acc.inc], chunks: [text | acc.chunks], used: acc.used + sep + len}

      rem_budget >= @min_clipped_section_chars ->
        clipped = String.slice(text, 0, rem_budget)
        new_inc = [path | acc.inc]

        %{
          inc: new_inc,
          omit: [path | acc.omit],
          chunks: [clipped | acc.chunks],
          used: acc.used + sep + String.length(clipped),
          full?: true
        }

      true ->
        %{acc | omit: [path | acc.omit], full?: true}
    end
  end

  defp build_marker([]), do: "\n... [TRUNCATED] ...\n"

  defp build_marker(files) do
    summary = files |> Enum.take(3) |> Enum.join(", ")
    suffix = if length(files) > 3, do: ", +#{length(files) - 3} more", else: ""
    "\n... [TRUNCATED: omitted/clipped files: #{summary}#{suffix}] ...\n"
  end
end
