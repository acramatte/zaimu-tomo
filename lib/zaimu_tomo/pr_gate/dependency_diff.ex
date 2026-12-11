defmodule ZaimuTomo.PrGate.DependencyDiff do
  @moduledoc """
  Structured dependency delta parser for `mix.exs` and `mix.lock` diffs.

  Parses `mix.lock` changes once into structured version records so
  security-sensitive bumps, major upgrades, minor bumps, and unparseable
  diff hunks are classified consistently and fail closed against fast-path
  exemptions.
  """

  @security_and_core_deps MapSet.new(~w(
    aws_signature
    bandit
    bcrypt_elixir
    comeonin
    db_connection
    ecto
    ecto_sql
    oban
    phoenix
    phoenix_html
    phoenix_live_view
    plug
    plug_crypto
    postgrex
    req
    req_llm
  ))

  @lock_line_regex ~r/^([+-])\s*"([a-z0-9_]+)":\s*\{:hex,\s*:[a-z0-9_]+,\s*"(\d+)\.(\d+)\.(\d+)(-[^"]+)?"/

  @type change_kind ::
          :patch
          | :minor
          | :major
          | :downgrade
          | :added
          | :removed
          | :unchanged_version
          | :prerelease

  @type delta :: %{
          package: String.t(),
          from: String.t() | nil,
          to: String.t() | nil,
          change_kind: change_kind(),
          sensitive?: boolean()
        }

  @doc "Returns the set of sensitive/core Hex package names requiring HITL."
  @spec security_and_core_deps() :: MapSet.t(String.t())
  def security_and_core_deps, do: @security_and_core_deps

  @doc """
  Parses a `mix.lock` unified diff patch into structured per-package deltas and
  counts any unparseable changed lines.
  """
  @spec parse_lockfile_deltas(String.t() | nil) ::
          {:ok, %{deltas: [delta()], unparseable_lines: non_neg_integer()}}
          | {:error, :missing_patch}
  def parse_lockfile_deltas(nil), do: {:error, :missing_patch}
  def parse_lockfile_deltas(""), do: {:error, :missing_patch}

  def parse_lockfile_deltas(patch) when is_binary(patch) do
    changed_lines = diff_changed_lines(patch)

    parsed =
      Enum.reduce(changed_lines, %{removed: %{}, added: %{}, unparseable: 0}, &parse_lock_line/2)

    packages =
      parsed.removed
      |> Map.keys()
      |> Kernel.++(Map.keys(parsed.added))
      |> Enum.uniq()
      |> Enum.sort()

    deltas = Enum.map(packages, &build_delta(&1, parsed.removed, parsed.added))
    {:ok, %{deltas: deltas, unparseable_lines: parsed.unparseable}}
  end

  @doc "Renders human-readable package version deltas from a `mix.lock` patch."
  @spec summarize_lockfile_patch(String.t() | nil) :: String.t()
  def summarize_lockfile_patch(patch) do
    case parse_lockfile_deltas(patch) do
      {:ok, %{deltas: [_ | _] = deltas, unparseable_lines: 0}} ->
        Enum.map_join(deltas, "\n", &format_delta/1)

      {:ok, %{deltas: deltas, unparseable_lines: unparseable}} ->
        lines = Enum.map(deltas, &format_delta/1)

        extra =
          if unparseable > 0, do: ["  (unparseable changed lines: #{unparseable})"], else: []

        Enum.join(lines ++ extra, "\n")

      {:error, :missing_patch} ->
        ""
    end
  end

  @doc """
  Returns `true` only when positive proof establishes every `mix.lock` delta is a
  patch-only upgrade of a non-sensitive Hex package with zero unparseable lines.
  """
  @spec patch_only_non_sensitive_lockfile?(String.t() | nil) :: boolean()
  def patch_only_non_sensitive_lockfile?(patch) do
    case parse_lockfile_deltas(patch) do
      {:ok, %{deltas: [_ | _] = deltas, unparseable_lines: 0}} ->
        Enum.all?(deltas, &(&1.change_kind == :patch and not &1.sensitive?))

      _ ->
        false
    end
  end

  @doc """
  Returns `true` if the PR title or dependency diffs indicate a major upgrade or
  touch any sensitive/core package.
  """
  @spec major_or_security_dep_bump?([map()], String.t()) :: boolean()
  def major_or_security_dep_bump?(files, title) do
    title_major_jump?(title) or Enum.any?(files, &dep_file_risky?/1)
  end

  @doc "Returns added/removed unified diff lines excluding `+++`/`---` headers."
  @spec diff_changed_lines(String.t()) :: [String.t()]
  def diff_changed_lines(patch) when is_binary(patch) do
    patch
    |> String.split("\n")
    |> Enum.filter(fn line ->
      (String.starts_with?(line, "+") and not String.starts_with?(line, "+++")) or
        (String.starts_with?(line, "-") and not String.starts_with?(line, "---"))
    end)
  end

  # -- Internal helpers --

  defp parse_lock_line(line, acc) do
    case Regex.run(@lock_line_regex, line) do
      [_, sign, pkg, maj, min, pat | rest] ->
        ver = build_version_info(maj, min, pat, List.first(rest))
        bucket = if sign == "-", do: :removed, else: :added
        Map.update!(acc, bucket, &Map.put(&1, pkg, ver))

      nil ->
        Map.update!(acc, :unparseable, &(&1 + 1))
    end
  end

  defp build_version_info(maj, min, pat, pre) do
    pre_str = pre || ""

    %{
      version: "#{maj}.#{min}.#{pat}#{pre_str}",
      tuple: {String.to_integer(maj), String.to_integer(min), String.to_integer(pat)},
      prerelease?: pre_str != ""
    }
  end

  defp build_delta(pkg, removed, added) do
    from_info = Map.get(removed, pkg)
    to_info = Map.get(added, pkg)

    %{
      package: pkg,
      from: from_info && from_info.version,
      to: to_info && to_info.version,
      change_kind: classify_change_kind(from_info, to_info),
      sensitive?: MapSet.member?(@security_and_core_deps, pkg)
    }
  end

  defp classify_change_kind(nil, _to), do: :added
  defp classify_change_kind(_from, nil), do: :removed
  defp classify_change_kind(%{prerelease?: true}, _to), do: :prerelease
  defp classify_change_kind(_from, %{prerelease?: true}), do: :prerelease
  defp classify_change_kind(%{version: same}, %{version: same}), do: :unchanged_version

  defp classify_change_kind(%{tuple: from_t}, %{tuple: to_t}) do
    compare_semver(from_t, to_t)
  end

  defp compare_semver({m1, _, _}, {m2, _, _}) when m2 > m1, do: :major
  defp compare_semver({m1, _, _}, {m2, _, _}) when m2 < m1, do: :downgrade
  defp compare_semver({_, n1, _}, {_, n2, _}) when n2 > n1, do: :minor
  defp compare_semver({_, n1, _}, {_, n2, _}) when n2 < n1, do: :downgrade
  defp compare_semver({_, _, p1}, {_, _, p2}) when p2 > p1, do: :patch
  defp compare_semver({_, _, p1}, {_, _, p2}) when p2 < p1, do: :downgrade
  defp compare_semver(_, _), do: :unchanged_version

  defp format_delta(d) do
    "  #{d.package}: #{d.from || "new"} -> #{d.to || "removed"} (#{d.change_kind})"
  end

  defp title_major_jump?(title) do
    case Regex.run(~r/\bfrom\s+(\d+)\.\d+\.\d+\s+to\s+(\d+)\.\d+\.\d+\b/i, title) do
      [_, from_major, to_major] -> String.to_integer(to_major) > String.to_integer(from_major)
      _ -> false
    end
  end

  defp dep_file_risky?(%{path: "mix.exs", patch: patch}) when is_binary(patch) do
    changed_lines = diff_changed_lines(patch)
    major_jump_in_lines?(changed_lines) or security_dep_touched?(changed_lines)
  end

  defp dep_file_risky?(%{path: "mix.exs"}), do: false

  defp dep_file_risky?(%{path: "mix.lock", patch: patch}) when is_binary(patch) do
    case parse_lockfile_deltas(patch) do
      {:ok, %{deltas: deltas}} ->
        Enum.any?(deltas, &(&1.change_kind == :major or &1.sensitive?))

      {:error, :missing_patch} ->
        false
    end
  end

  defp dep_file_risky?(_file), do: false

  defp major_jump_in_lines?(lines) do
    removed = extract_mix_dep_majors(lines, "-")
    added = extract_mix_dep_majors(lines, "+")

    Enum.any?(added, fn {dep, new_major} ->
      case Map.get(removed, dep) do
        old_major when is_integer(old_major) -> new_major > old_major
        nil -> false
      end
    end)
  end

  defp extract_mix_dep_majors(lines, sign) do
    lines
    |> Enum.filter(&String.starts_with?(&1, sign))
    |> Enum.reduce(%{}, fn line, acc ->
      case Regex.run(~r/\{:([a-z0-9_]+),\s*"[^"]*?(\d+)\.\d+/, line) do
        [_, pkg, major] -> Map.put(acc, pkg, String.to_integer(major))
        _ -> acc
      end
    end)
  end

  defp security_dep_touched?(lines) do
    Enum.any?(lines, fn line ->
      case Regex.run(~r/\{:([a-z0-9_]+),/, line) do
        [_, dep] -> MapSet.member?(@security_and_core_deps, dep)
        _ -> false
      end
    end)
  end
end
