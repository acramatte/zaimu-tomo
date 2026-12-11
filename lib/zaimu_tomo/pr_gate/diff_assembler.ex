defmodule ZaimuTomo.PrGate.DiffAssembler do
  @moduledoc """
  Priority-ordered diff assembler with explicit completeness accounting.

  Assembles diff evidence in risk order (production files -> test infra & tests
  -> `mix.lock` summaries -> docs/manifests), reserves budget for truncation
  markers so they are never clipped away, and reports whether every relevant
  file change is completely represented.
  """

  alias ZaimuTomo.PrGate.DependencyDiff

  @default_max_diff_chars 32_000
  @min_clipped_section_chars 120
  @marker_prefix "\n... [TRUNCATED: omitted/clipped files: "
  @marker_suffix "] ...\n"

  @doc "Returns the default diff budget shared across collectors and JevClient."
  @spec default_max_diff_chars() :: pos_integer()
  def default_max_diff_chars, do: @default_max_diff_chars

  @doc """
  Assembles a priority-ordered, bounded diff from normalized files and
  zone classifications, returning explicit completeness metadata.
  """
  @spec assemble_diff([map()], map(), pos_integer()) :: map()
  def assemble_diff(files, zones_by_file, max_chars \\ @default_max_diff_chars)
      when is_list(files) and is_map(zones_by_file) do
    sections = build_sections(files, zones_by_file)

    missing_patch_files =
      Enum.filter(sections, &(&1.kind == :missing_patch)) |> Enum.map(& &1.path)

    renderable = Enum.filter(sections, &(&1.kind in [:include, :lock_summary]))

    full_body = Enum.map_join(renderable, "\n", & &1.text)
    original_chars = String.length(full_body)

    pack_sections(renderable, missing_patch_files, full_body, original_chars, max_chars)
  end

  @doc "Truncates raw text cleanly while preserving a visible truncation marker."
  @spec truncate_with_marker(String.t(), pos_integer(), [String.t()]) :: String.t()
  def truncate_with_marker(text, max_chars, omitted \\ ["diff"]) when is_binary(text) do
    if String.length(text) <= max_chars do
      text
    else
      marker = build_marker(omitted)
      budget = max(max_chars - String.length(marker), 0)
      String.slice(text, 0, budget) <> marker
    end
  end

  # -- Section building & priority ordering --

  defp build_sections(files, zones_by_file) do
    files
    |> Enum.sort_by(fn f -> {zone_priority(f.path, zones_by_file[f.path]), f.path} end)
    |> Enum.map(&to_section(&1, zones_by_file[&1.path]))
  end

  defp zone_priority(path, zone) do
    cond do
      zone not in [:tests_only, :test_infra, :docs_and_meta, :lockfile_only, :release_manifest] and
          not String.starts_with?(path, "test/") ->
        0

      zone in [:test_infra, :tests_only] ->
        1

      path == "mix.lock" ->
        2

      true ->
        3
    end
  end

  defp to_section(%{path: "assets/package-lock.json"}, _zone) do
    %{path: "assets/package-lock.json", kind: :missing_patch, text: ""}
  end

  defp to_section(%{path: "mix.lock", patch: patch} = file, _zone) do
    case DependencyDiff.summarize_lockfile_patch(patch) do
      "" ->
        missing_or_empty(file)

      summary ->
        %{
          path: "mix.lock",
          kind: :lock_summary,
          text: "--- mix.lock (summarized package version deltas)\n" <> summary
        }
    end
  end

  defp to_section(%{path: path, patch: patch}, _zone) when is_binary(patch) and patch != "" do
    %{path: path, kind: :include, text: "--- #{path}\n#{patch}"}
  end

  defp to_section(file, _zone), do: missing_or_empty(file)

  defp missing_or_empty(%{path: path, additions: add, deletions: del}) when add + del > 0 do
    %{path: path, kind: :missing_patch, text: ""}
  end

  defp missing_or_empty(%{path: path}) do
    %{path: path, kind: :empty, text: ""}
  end

  # -- Packing with marker budget --

  defp pack_sections(renderable, missing_files, full_body, original_chars, max_chars) do
    if original_chars <= max_chars do
      diff_complete? = missing_files == []

      diff_body =
        if missing_files == [] do
          full_body
        else
          marker = build_marker(missing_files)
          budget = max(max_chars - String.length(marker), 0)
          trim_if_needed(full_body, budget) <> marker
        end

      %{
        diff_body: diff_body,
        diff_complete?: diff_complete?,
        diff_truncated?: missing_files != [],
        diff_included_files: Enum.map(renderable, & &1.path),
        diff_omitted_files: missing_files,
        diff_original_chars: original_chars,
        diff_sent_chars: String.length(diff_body)
      }
    else
      pack_truncated(renderable, missing_files, original_chars, max_chars)
    end
  end

  defp pack_truncated(renderable, missing_files, original_chars, max_chars) do
    state = %{included: [], omitted: [], chunks: [], used: 0, full?: false}
    packed = Enum.reduce(renderable, state, &greedy_add(&1, &2, max_chars))

    included = Enum.reverse(packed.included)
    omitted = (Enum.reverse(packed.omitted) ++ missing_files) |> Enum.uniq()
    marker = build_marker(omitted)
    budget = max(max_chars - String.length(marker), 0)
    raw_body = packed.chunks |> Enum.reverse() |> Enum.join("\n")
    diff_body = String.slice(raw_body, 0, budget) <> marker

    %{
      diff_body: diff_body,
      diff_complete?: false,
      diff_truncated?: true,
      diff_included_files: included,
      diff_omitted_files: omitted,
      diff_original_chars: original_chars,
      diff_sent_chars: String.length(diff_body)
    }
  end

  defp greedy_add(sec, %{full?: true} = acc, _max_chars) do
    %{acc | omitted: [sec.path | acc.omitted]}
  end

  defp greedy_add(sec, acc, max_chars) do
    sep = if acc.chunks == [], do: 0, else: 1
    sec_len = String.length(sec.text)
    reserve = 220
    remaining = max_chars - reserve - acc.used - sep

    cond do
      sec_len <= remaining ->
        %{
          acc
          | included: [sec.path | acc.included],
            chunks: [sec.text | acc.chunks],
            used: acc.used + sep + sec_len
        }

      remaining >= @min_clipped_section_chars ->
        clipped = String.slice(sec.text, 0, remaining)

        %{
          acc
          | included: [sec.path | acc.included],
            omitted: [sec.path | acc.omitted],
            chunks: [clipped | acc.chunks],
            used: acc.used + sep + String.length(clipped),
            full?: true
        }

      true ->
        %{acc | omitted: [sec.path | acc.omitted], full?: true}
    end
  end

  defp build_marker([]), do: "\n... [TRUNCATED] ...\n"

  defp build_marker(files) do
    summary = files |> Enum.take(3) |> Enum.join(", ")
    suffix = if length(files) > 3, do: ", +#{length(files) - 3} more", else: ""
    @marker_prefix <> summary <> suffix <> @marker_suffix
  end

  defp trim_if_needed(text, budget) do
    if String.length(text) > budget, do: String.slice(text, 0, budget), else: text
  end
end
