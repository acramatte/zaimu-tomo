defmodule ZaimuTomo.PrGate.DependencyDiff do
  @moduledoc """
  Structured dependency delta parser for `mix.exs` and `mix.lock` diffs.

  Requires positive proof that every `mix.lock` delta is a patch-only upgrade of
  a non-sensitive dependency before qualifying for Tier-0 auto-merge.
  """

  @security_and_core_deps MapSet.new(~w(
    aws_signature bandit bcrypt_elixir comeonin db_connection ecto ecto_sql oban
    phoenix phoenix_html phoenix_live_view plug plug_crypto postgrex req req_llm
  ))

  @lock_line_regex ~r/\A([+-])\s*"([a-z0-9_]+)":\s*(\{:hex, .+\}),\s*\z/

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

  @doc "Parses a `mix.lock` patch into structured per-package deltas and unparseable line count."
  @spec parse_lockfile_deltas(String.t() | nil) ::
          {:ok, %{deltas: [delta()], unparseable_lines: non_neg_integer()}}
          | {:error, :missing_patch}
  def parse_lockfile_deltas(patch) when patch in [nil, ""], do: {:error, :missing_patch}

  def parse_lockfile_deltas(patch) when is_binary(patch) do
    acc =
      patch
      |> diff_changed_lines()
      |> Enum.reduce(%{removed: %{}, added: %{}, unparseable: 0}, &parse_lock_line/2)

    pkgs = (Map.keys(acc.removed) ++ Map.keys(acc.added)) |> Enum.uniq() |> Enum.sort()

    {:ok,
     %{
       deltas: Enum.map(pkgs, &build_delta(&1, acc.removed, acc.added)),
       unparseable_lines: acc.unparseable
     }}
  end

  @doc "Summarizes fully parsed Hex patches, leaving other patches for raw review."
  @spec summarize_lockfile_patch(String.t() | nil) :: String.t()
  def summarize_lockfile_patch(patch) do
    case parse_lockfile_deltas(patch) do
      {:ok, %{deltas: deltas, unparseable_lines: 0}} ->
        Enum.map_join(
          deltas,
          "\n",
          &"  #{&1.package}: #{&1.from || "new"} -> #{&1.to || "removed"} (#{&1.change_kind})"
        )

      _ ->
        ""
    end
  end

  @doc "Returns `true` only when every `mix.lock` delta is a non-sensitive `:patch` with 0 unparseable lines."
  @spec patch_only_non_sensitive_lockfile?(String.t() | nil) :: boolean()
  def patch_only_non_sensitive_lockfile?(patch) do
    case parse_lockfile_deltas(patch) do
      {:ok, %{deltas: [_ | _] = deltas, unparseable_lines: 0}} ->
        Enum.all?(deltas, &(&1.change_kind == :patch and not &1.sensitive?))

      _ ->
        false
    end
  end

  @doc "Returns `true` when title or dependency patches indicate a major bump or sensitive package."
  @spec major_or_security_dep_bump?([map()], String.t()) :: boolean()
  def major_or_security_dep_bump?(files, title),
    do: title_major_jump?(title) or Enum.any?(files, &dep_file_risky?/1)

  @doc "Returns added/removed unified diff lines excluding `+++`/`---` headers."
  @spec diff_changed_lines(String.t()) :: [String.t()]
  def diff_changed_lines(patch) when is_binary(patch) do
    lines = String.split(patch, "\n")
    # Only the pre-hunk file headers are metadata; +++ inside a hunk is content.
    content =
      case Enum.drop_while(lines, &(not String.starts_with?(&1, "@@ "))) do
        [] -> lines
        hunks -> hunks
      end

    Enum.filter(content, &String.starts_with?(&1, ["+", "-"]))
  end

  defp parse_lock_line(line, acc) do
    with [_, sign, pkg, entry] <- Regex.run(@lock_line_regex, line),
         side = if(sign == "-", do: :removed, else: :added),
         false <- Map.has_key?(acc[side], pkg),
         {:ok, version} <- hex_version(pkg, entry),
         {:ok, v} <- Version.parse(version) do
      info = %{
        version: version,
        tuple: {v.major, v.minor, v.patch},
        prerelease?: v.pre != [] or v.build != nil
      }

      put_in(acc, [side, pkg], info)
    else
      _ -> %{acc | unparseable: acc.unparseable + 1}
    end
  end

  # Parse the whole tuple as data. Never evaluate a PR lockfile or intern its atoms.
  defp hex_version(pkg, entry) do
    opts = [static_atoms_encoder: fn name, _ -> {:ok, {:atom, name}} end]

    with {:ok, {:{}, _, fields} = ast} <- Code.string_to_quoted(entry, opts),
         [{:atom, "hex"}, {:atom, ^pkg}, version, hash, tools, deps, "hexpm", outer] <- fields,
         true <- is_binary(version) and is_binary(hash) and is_binary(outer),
         true <- is_list(tools) and is_list(deps) and Macro.quoted_literal?(ast) do
      {:ok, version}
    else
      _ -> :error
    end
  end

  defp build_delta(pkg, removed, added) do
    {from_i, to_i} = {removed[pkg], added[pkg]}

    %{
      package: pkg,
      from: from_i && from_i.version,
      to: to_i && to_i.version,
      change_kind: classify_change_kind(from_i, to_i),
      sensitive?: MapSet.member?(@security_and_core_deps, pkg)
    }
  end

  defp classify_change_kind(nil, _), do: :added
  defp classify_change_kind(_, nil), do: :removed
  defp classify_change_kind(%{prerelease?: true}, _), do: :prerelease
  defp classify_change_kind(_, %{prerelease?: true}), do: :prerelease
  defp classify_change_kind(%{version: same}, %{version: same}), do: :unchanged_version

  defp classify_change_kind(%{tuple: t1}, %{tuple: t2}) when t2 < t1, do: :downgrade
  defp classify_change_kind(%{tuple: {m1, _, _}}, %{tuple: {m2, _, _}}) when m2 > m1, do: :major
  defp classify_change_kind(%{tuple: {_, n1, _}}, %{tuple: {_, n2, _}}) when n2 > n1, do: :minor
  defp classify_change_kind(%{tuple: {_, _, p1}}, %{tuple: {_, _, p2}}) when p2 > p1, do: :patch
  defp classify_change_kind(_, _), do: :unchanged_version

  defp title_major_jump?(title) do
    case Regex.run(~r/\bfrom\s+(\d+)\.\d+\.\d+\s+to\s+(\d+)\.\d+\.\d+\b/i, title) do
      [_, from_m, to_m] -> String.to_integer(to_m) > String.to_integer(from_m)
      _ -> false
    end
  end

  defp dep_file_risky?(%{path: "mix.exs", patch: patch}) when is_binary(patch) do
    lines = diff_changed_lines(patch)
    removed = extract_mix_dep_majors(lines, "-")
    added = extract_mix_dep_majors(lines, "+")
    major? = Enum.any?(added, fn {dep, m} -> is_integer(removed[dep]) and m > removed[dep] end)
    major? or Enum.any?(lines, &sensitive_mix_line?/1)
  end

  defp dep_file_risky?(%{path: "mix.lock", patch: patch}) when is_binary(patch) do
    case parse_lockfile_deltas(patch) do
      {:ok, %{deltas: deltas}} -> Enum.any?(deltas, &(&1.change_kind == :major or &1.sensitive?))
      {:error, :missing_patch} -> false
    end
  end

  defp dep_file_risky?(_), do: false

  defp extract_mix_dep_majors(lines, sign) do
    for line <- lines,
        String.starts_with?(line, sign),
        [_, pkg, maj] <- [Regex.run(~r/\{:([a-z0-9_]+),\s*"[^"]*?(\d+)\.\d+/, line)],
        into: %{},
        do: {pkg, String.to_integer(maj)}
  end

  defp sensitive_mix_line?(line) do
    case Regex.run(~r/\{:([a-z0-9_]+),/, line) do
      [_, dep] -> MapSet.member?(@security_and_core_deps, dep)
      _ -> false
    end
  end
end
