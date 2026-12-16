defmodule ZaimuTomo.PrGate.DependencyGraph do
  @moduledoc """
  Builds and queries the repository module dependency graph combining Elixir AST
  extraction (with remote-call traversal) and the Mix `compile.elixir` manifest,
  plus dispatch-hub bounded reverse BFS.
  """

  alias Mix.Compilers.Elixir, as: CompilerManifest

  @dispatch_hubs MapSet.new(["ZaimuTomoWeb.Router", "ZaimuTomo.Application"])

  @type graph :: %{
          file_to_modules: %{String.t() => [String.t()]},
          dependencies: %{String.t() => MapSet.t(String.t())}
        }

  @doc "Builds a module dependency graph across all `.ex` files under `lib/`."
  @spec build_dependency_graph(Path.t(), keyword()) :: graph()
  def build_dependency_graph(repo_root \\ ".", opts \\ []) do
    if opts[:base] && not same_lib_tree?(repo_root, opts[:base]) do
      base_graph(repo_root, opts[:base])
    else
      graph =
        repo_root
        |> Path.join("lib/**/*.ex")
        |> Path.wildcard()
        |> Enum.reduce(empty_graph(), fn file, acc ->
          add_source(acc, Path.relative_to(file, repo_root), File.read!(file))
        end)

      maybe_merge_manifest(graph, repo_root, opts)
    end
  end

  defp same_lib_tree?(root, base) do
    git!(root, ["diff", "--no-ext-diff", "--no-textconv", "--name-only", base, "--", "lib/"]) ==
      ""
  end

  # A stacked base is untrusted. Read its blobs without checking out or compiling it.
  defp base_graph(root, base) do
    tree = git!(root, ["ls-tree", "-rz", base, "--", "lib/"])

    for record <- String.split(tree, "\0", trim: true),
        [info, path] = String.split(record, "\t", parts: 2),
        String.ends_with?(path, ".ex"),
        reduce: empty_graph() do
      acc ->
        [_, "blob", oid] = String.split(info)
        add_source(acc, path, git!(root, ["cat-file", "blob", oid]))
    end
  end

  defp git!(root, args) do
    {out, 0} = System.cmd("git", args, cd: root)
    out
  end

  defp empty_graph, do: %{file_to_modules: %{}, dependencies: %{}}

  defp add_source(graph, path, source) do
    ast = Code.string_to_quoted!(source, file: path, warn_on_unnecessary_quotes: false)
    {mods, deps, _} = walk_ast(ast, {[], MapSet.new(), %{}})
    graph |> put_in([:file_to_modules, path], Enum.reverse(mods)) |> merge_module_deps(mods, deps)
  end

  defp maybe_merge_manifest(graph, repo_root, opts) do
    if Keyword.get(opts, :include_compiler_manifest, true) and
         Path.expand(repo_root) == Path.expand("."),
       do: merge_compiler_manifest(graph),
       else: graph
  end

  @doc "Computes direct and hub-bounded transitive reverse dependents for `changed_files`."
  @spec reverse_dependents(graph(), [String.t()]) :: map()
  def reverse_dependents(graph, changed_files) do
    rev_adj = build_reverse_adjacency(graph.dependencies)

    per_file =
      changed_files
      |> Enum.filter(&Map.has_key?(graph.file_to_modules, &1))
      |> Map.new(&{&1, mods_stats(rev_adj, graph.file_to_modules[&1])})

    seed_mods =
      changed_files |> Enum.flat_map(&Map.get(graph.file_to_modules, &1, [])) |> Enum.uniq()

    %{
      direct: rev_adj |> union_direct(seed_mods) |> MapSet.difference(MapSet.new(seed_mods)),
      transitive: bfs_reverse(rev_adj, seed_mods),
      per_file: per_file
    }
  end

  @doc "Returns the top `limit` production files ranked by transitive fan-in."
  @spec top_fan_in(graph(), pos_integer()) :: [map()]
  def top_fan_in(graph, limit \\ 10) do
    rev_adj = build_reverse_adjacency(graph.dependencies)

    graph.file_to_modules
    |> Enum.map(fn {path, mods} ->
      s = mods_stats(rev_adj, mods)

      %{
        path: path,
        modules: s.modules,
        direct_dependents: s.direct_count,
        transitive_dependents: s.transitive_count
      }
    end)
    |> Enum.sort_by(&{-&1.transitive_dependents, -&1.direct_dependents, &1.path})
    |> Enum.take(limit)
  end

  defp mods_stats(rev_adj, mods) do
    direct = rev_adj |> union_direct(mods) |> MapSet.difference(MapSet.new(mods))

    %{
      modules: mods,
      direct_count: MapSet.size(direct),
      transitive_count: MapSet.size(bfs_reverse(rev_adj, mods))
    }
  end

  defp merge_compiler_manifest(graph) do
    manifest = Path.join(Mix.Project.manifest_path(), "compile.elixir")

    if Code.ensure_loaded?(CompilerManifest) and File.exists?(manifest) do
      {_mods, sources} = CompilerManifest.read_manifest(manifest)
      Enum.reduce(sources, graph, &merge_source_entry/2)
    else
      graph
    end
  rescue
    _ -> graph
  end

  defp merge_source_entry({file, tuple}, acc)
       when is_binary(file) and is_tuple(tuple) and tuple_size(tuple) >= 8 do
    if String.starts_with?(file, "lib/") and elem(tuple, 0) == :source do
      mods = tuple |> elem(tuple_size(tuple) - 1) |> List.wrap() |> mod_names(false)

      deps =
        [4, 5, 6] |> Enum.flat_map(&List.wrap(elem(tuple, &1))) |> mod_names(true) |> MapSet.new()

      merged_mods = (Map.get(acc.file_to_modules, file, []) ++ mods) |> Enum.uniq()
      acc |> maybe_put_file_mods(file, merged_mods) |> merge_module_deps(mods, deps)
    else
      acc
    end
  end

  defp merge_source_entry(_, acc), do: acc

  defp maybe_put_file_mods(acc, _file, []), do: acc
  defp maybe_put_file_mods(acc, file, mods), do: put_in(acc, [:file_to_modules, file], mods)

  defp mod_names(atoms, app_only?), do: Enum.flat_map(atoms, &to_mod_name(&1, app_only?))

  defp to_mod_name(mod, app_only?) when is_atom(mod) do
    case Atom.to_string(mod) do
      "Elixir." <> name when not app_only? -> [name]
      "Elixir." <> name -> if(app_module?(name), do: [name], else: [])
      _ -> []
    end
  end

  defp to_mod_name(_, _), do: []

  defp walk_ast({:defmodule, _, [{:__aliases__, _, parts}, [do: body]]}, {mods, deps, aliases}) do
    {nested, body_deps, _} = walk_ast(body, {[], deps, %{}})
    {[Enum.map_join(parts, ".", &Atom.to_string/1) | nested ++ mods], body_deps, aliases}
  end

  defp walk_ast({:alias, _, [arg | opts]}, {mods, deps, aliases}) do
    {new_deps, new_aliases} = register_alias(arg, opts, deps, aliases)
    {mods, new_deps, new_aliases}
  end

  defp walk_ast({dir, _, [{:__aliases__, _, parts} | rest]}, {mods, deps, aliases})
       when dir in [:import, :use, :require],
       do:
         Enum.reduce(
           rest,
           {mods, maybe_put_dep(deps, resolve_alias(parts, aliases)), aliases},
           &walk_ast/2
         )

  defp walk_ast({:., _, [target, _fun]}, state), do: walk_ast(target, state)

  defp walk_ast({:__aliases__, _, parts}, {mods, deps, aliases}),
    do: {mods, maybe_put_dep(deps, resolve_alias(parts, aliases)), aliases}

  defp walk_ast({node, _meta, args}, state) when is_list(args),
    do: Enum.reduce(args, walk_ast(node, state), &walk_ast/2)

  defp walk_ast({l, r}, state), do: walk_ast(r, walk_ast(l, state))
  defp walk_ast(list, state) when is_list(list), do: Enum.reduce(list, state, &walk_ast/2)
  defp walk_ast(_, state), do: state

  defp register_alias({{:., _, [{:__aliases__, _, pfx}, :{}]}, _, subs}, _, deps, aliases) do
    base = Enum.map(pfx, &Atom.to_string/1)

    Enum.reduce(subs, {deps, aliases}, fn {:__aliases__, _, sub}, {d_acc, a_acc} ->
      full = Enum.join(base ++ Enum.map(sub, &Atom.to_string/1), ".")
      {maybe_put_dep(d_acc, full), Map.put(a_acc, full |> String.split(".") |> List.last(), full)}
    end)
  end

  defp register_alias({:__aliases__, _, parts}, opts, deps, aliases) do
    full = resolve_alias(parts, aliases)

    short =
      case opts do
        [[{:as, {:__aliases__, _, [s | _]}}]] -> Atom.to_string(s)
        _ -> full |> String.split(".") |> List.last()
      end

    {maybe_put_dep(deps, full), Map.put(aliases, short, full)}
  end

  defp register_alias(_, _, deps, aliases), do: {deps, aliases}

  defp resolve_alias([first | rest], aliases) when is_atom(first) do
    case {Map.get(aliases, Atom.to_string(first)), rest} do
      {nil, _} -> Enum.map_join([first | rest], ".", &Atom.to_string/1)
      {resolved, []} -> resolved
      {resolved, _} -> resolved <> "." <> Enum.map_join(rest, ".", &Atom.to_string/1)
    end
  end

  defp resolve_alias(_, _), do: ""

  defp maybe_put_dep(deps, mod), do: if(app_module?(mod), do: MapSet.put(deps, mod), else: deps)

  defp app_module?(mod),
    do:
      mod in ["ZaimuTomo", "ZaimuTomoWeb"] or
        String.starts_with?(mod, ["ZaimuTomo.", "ZaimuTomoWeb."])

  defp merge_module_deps(acc, [], _), do: acc

  defp merge_module_deps(acc, mods, deps) do
    Enum.reduce(mods, acc, fn mod, inner ->
      clean = MapSet.delete(deps, mod)

      Map.update!(
        inner,
        :dependencies,
        &Map.update(&1, mod, clean, fn old -> MapSet.union(old, clean) end)
      )
    end)
  end

  defp build_reverse_adjacency(dependencies) do
    for {caller, targets} <- dependencies, target <- targets, reduce: %{} do
      acc -> Map.update(acc, target, MapSet.new([caller]), &MapSet.put(&1, caller))
    end
  end

  defp union_direct(rev_adj, mods),
    do: Enum.reduce(mods, MapSet.new(), &MapSet.union(&2, Map.get(rev_adj, &1, MapSet.new())))

  defp bfs_reverse(rev_adj, seeds) do
    seed_set = MapSet.new(seeds)
    do_bfs(:queue.from_list(seeds), seed_set, MapSet.new(), seed_set, rev_adj)
  end

  defp do_bfs(queue, visited, discovered, seeds, rev_adj) do
    case :queue.out(queue) do
      {{:value, mod}, rest} ->
        if MapSet.member?(@dispatch_hubs, mod) and not MapSet.member?(seeds, mod) do
          do_bfs(rest, visited, discovered, seeds, rev_adj)
        else
          expand(rest, mod, visited, discovered, seeds, rev_adj)
        end

      {:empty, _} ->
        discovered
    end
  end

  defp expand(rest, mod, visited, discovered, seeds, rev_adj) do
    {q, v, d} =
      Enum.reduce(Map.get(rev_adj, mod, MapSet.new()), {rest, visited, discovered}, fn dep,
                                                                                       {q, v, d} ->
        if MapSet.member?(v, dep),
          do: {q, v, d},
          else: {:queue.in(dep, q), MapSet.put(v, dep), MapSet.put(d, dep)}
      end)

    do_bfs(q, v, d, seeds, rev_adj)
  end
end
