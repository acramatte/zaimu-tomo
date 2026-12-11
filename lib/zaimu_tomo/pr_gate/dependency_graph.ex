defmodule ZaimuTomo.PrGate.DependencyGraph do
  @moduledoc """
  Builds and queries the repository module dependency graph combining Elixir AST
  extraction (with explicit remote-call traversal) and the Mix compiler manifest
  (`compile.elixir`) when available, plus dispatch-hub bounded reverse BFS.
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
    files =
      repo_root
      |> Path.join("lib/**/*.ex")
      |> Path.wildcard()
      |> Enum.sort()

    ast_graph =
      Enum.reduce(files, %{file_to_modules: %{}, dependencies: %{}}, fn file, acc ->
        rel = Path.relative_to(file, repo_root)
        {mods, deps} = extract_file_modules_and_deps(file)

        acc
        |> put_in([:file_to_modules, rel], mods)
        |> merge_module_deps(mods, deps)
      end)

    if Keyword.get(opts, :include_compiler_manifest, true) and
         Path.expand(repo_root) == Path.expand(".") do
      merge_compiler_manifest(ast_graph)
    else
      ast_graph
    end
  end

  @doc "Computes direct and transitive reverse dependents for `changed_files`."
  @spec reverse_dependents(graph(), [String.t()]) :: map()
  def reverse_dependents(graph, changed_files) do
    reverse_adj = build_reverse_adjacency(graph.dependencies)

    per_file =
      changed_files
      |> Enum.filter(&Map.has_key?(graph.file_to_modules, &1))
      |> Map.new(&{&1, file_dependent_stats(reverse_adj, graph.file_to_modules, &1)})

    seed_mods =
      changed_files
      |> Enum.flat_map(&Map.get(graph.file_to_modules, &1, []))
      |> MapSet.new()

    all_direct =
      seed_mods
      |> then(&union_direct(reverse_adj, MapSet.to_list(&1)))
      |> MapSet.difference(seed_mods)

    all_transitive = seed_mods |> MapSet.to_list() |> then(&bfs_reverse(reverse_adj, &1))

    %{direct: all_direct, transitive: all_transitive, per_file: per_file}
  end

  @doc "Returns the top `limit` production files ranked by transitive fan-in."
  @spec top_fan_in(graph(), pos_integer()) :: [map()]
  def top_fan_in(graph, limit \\ 10) do
    reverse_adj = build_reverse_adjacency(graph.dependencies)

    graph.file_to_modules
    |> Enum.map(fn {path, mods} ->
      stats = mods_dependent_stats(reverse_adj, mods)
      Map.merge(%{path: path}, stats)
    end)
    |> Enum.sort_by(&{-&1.transitive_count, -&1.direct_count, &1.path})
    |> Enum.map(fn row ->
      %{
        path: row.path,
        modules: row.modules,
        direct_dependents: row.direct_count,
        transitive_dependents: row.transitive_count
      }
    end)
    |> Enum.take(limit)
  end

  defp file_dependent_stats(reverse_adj, file_to_modules, path) do
    mods = Map.fetch!(file_to_modules, path)
    mods_dependent_stats(reverse_adj, mods)
  end

  defp mods_dependent_stats(reverse_adj, mods) do
    seed_set = MapSet.new(mods)
    direct = reverse_adj |> union_direct(mods) |> MapSet.difference(seed_set)
    transitive = bfs_reverse(reverse_adj, mods)

    %{
      modules: mods,
      direct_count: MapSet.size(direct),
      transitive_count: MapSet.size(transitive)
    }
  end

  # -- Compiler manifest merge --

  defp merge_compiler_manifest(graph) do
    manifest = Path.join(Mix.Project.manifest_path(), "compile.elixir")

    if Code.ensure_loaded?(CompilerManifest) and File.exists?(manifest) do
      do_merge_compiler_manifest(graph, manifest)
    else
      graph
    end
  rescue
    _ -> graph
  end

  defp do_merge_compiler_manifest(graph, manifest) do
    {_mods, sources} = CompilerManifest.read_manifest(manifest)

    Enum.reduce(sources, graph, fn {file, source_tuple}, acc ->
      merge_source_entry(acc, file, source_tuple)
    end)
  end

  defp merge_source_entry(acc, file, source_tuple)
       when is_binary(file) and is_tuple(source_tuple) and tuple_size(source_tuple) >= 8 do
    if String.starts_with?(file, "lib/") and elem(source_tuple, 0) == :source do
      mods = source_modules(source_tuple)
      deps = source_dependencies(source_tuple)

      acc
      |> merge_file_modules(file, mods)
      |> merge_module_deps(mods, deps)
    else
      acc
    end
  end

  defp merge_source_entry(acc, _file, _source_tuple), do: acc

  defp source_modules(source_tuple) do
    source_tuple
    |> elem(tuple_size(source_tuple) - 1)
    |> List.wrap()
    |> Enum.map(&module_to_string/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp source_dependencies(source_tuple) do
    [4, 5, 6]
    |> Enum.flat_map(fn idx -> elem(source_tuple, idx) |> List.wrap() end)
    |> Enum.map(&module_to_string/1)
    |> Enum.filter(&app_module?/1)
    |> MapSet.new()
  end

  defp module_to_string(mod) when is_atom(mod) do
    case Atom.to_string(mod) do
      "Elixir." <> name -> name
      _ -> ""
    end
  end

  defp module_to_string(_), do: ""

  defp merge_file_modules(acc, _file, []), do: acc

  defp merge_file_modules(acc, file, mods) do
    existing = Map.get(acc.file_to_modules, file, [])
    merged = (existing ++ mods) |> Enum.uniq()
    put_in(acc, [:file_to_modules, file], merged)
  end

  # -- AST dependency extraction --

  defp extract_file_modules_and_deps(file) do
    source = File.read!(file)

    case Code.string_to_quoted(source, file: file, warn_on_unnecessary_quotes: false) do
      {:ok, ast} ->
        {mods, deps, _aliases} = walk_ast(ast, {[], MapSet.new(), %{}})
        {Enum.reverse(mods), deps}

      {:error, _reason} ->
        {[], MapSet.new()}
    end
  end

  defp walk_ast({:defmodule, _, [{:__aliases__, _, parts}, [do: body]]}, {mods, deps, aliases}) do
    mod_name = Enum.map_join(parts, ".", &Atom.to_string/1)
    {nested_mods, body_deps, _inner_aliases} = walk_ast(body, {[], deps, %{}})
    {[mod_name | nested_mods ++ mods], body_deps, aliases}
  end

  defp walk_ast({:alias, _, [arg | opts]}, {mods, deps, aliases}) do
    {new_deps, new_aliases} = register_alias(arg, opts, deps, aliases)
    {mods, new_deps, new_aliases}
  end

  defp walk_ast({directive, _, [{:__aliases__, _, parts} | rest]}, {mods, deps, aliases})
       when directive in [:import, :use, :require] do
    mod_name = resolve_alias(parts, aliases)
    state = {mods, maybe_put_app_dep(deps, mod_name), aliases}
    Enum.reduce(rest, state, &walk_ast/2)
  end

  defp walk_ast({:., _, [target, _fun]}, state) do
    walk_ast(target, state)
  end

  defp walk_ast({:__aliases__, _, parts}, {mods, deps, aliases}) do
    mod_name = resolve_alias(parts, aliases)
    {mods, maybe_put_app_dep(deps, mod_name), aliases}
  end

  defp walk_ast({node, _meta, args}, state) when is_list(args) do
    state = walk_ast(node, state)
    Enum.reduce(args, state, &walk_ast/2)
  end

  defp walk_ast({left, right}, state) do
    state = walk_ast(left, state)
    walk_ast(right, state)
  end

  defp walk_ast(list, state) when is_list(list) do
    Enum.reduce(list, state, &walk_ast/2)
  end

  defp walk_ast(_other, state), do: state

  # Multi-alias: alias Foo.Bar.{Baz, Qux}
  defp register_alias(
         {{:., _, [{:__aliases__, _, prefix_parts}, :{}]}, _, sub_aliases},
         _opts,
         deps,
         aliases
       ) do
    prefix = Enum.map(prefix_parts, &Atom.to_string/1)

    Enum.reduce(sub_aliases, {deps, aliases}, fn {:__aliases__, _, sub_parts}, {d_acc, a_acc} ->
      full_parts = prefix ++ Enum.map(sub_parts, &Atom.to_string/1)
      full_name = Enum.join(full_parts, ".")
      short_name = List.last(full_parts)

      {maybe_put_app_dep(d_acc, full_name), Map.put(a_acc, short_name, full_name)}
    end)
  end

  defp register_alias({:__aliases__, _, parts}, opts, deps, aliases) do
    full_name = resolve_alias(parts, aliases)
    short_name = alias_short_name(opts, full_name)
    {maybe_put_app_dep(deps, full_name), Map.put(aliases, short_name, full_name)}
  end

  defp register_alias(_other, _opts, deps, aliases), do: {deps, aliases}

  defp alias_short_name([[{:as, {:__aliases__, _, [short | _]}}]], _full_name),
    do: Atom.to_string(short)

  defp alias_short_name(_opts, full_name), do: full_name |> String.split(".") |> List.last()

  defp resolve_alias([first | rest], aliases) when is_atom(first) do
    first_str = Atom.to_string(first)

    case Map.get(aliases, first_str) do
      nil ->
        Enum.map_join([first | rest], ".", &Atom.to_string/1)

      resolved when rest == [] ->
        resolved

      resolved ->
        resolved <> "." <> Enum.map_join(rest, ".", &Atom.to_string/1)
    end
  end

  defp resolve_alias(_parts, _aliases), do: ""

  defp maybe_put_app_dep(deps, mod_name) do
    if app_module?(mod_name), do: MapSet.put(deps, mod_name), else: deps
  end

  defp app_module?(mod_name) do
    mod_name == "ZaimuTomo" or
      mod_name == "ZaimuTomoWeb" or
      String.starts_with?(mod_name, "ZaimuTomo.") or
      String.starts_with?(mod_name, "ZaimuTomoWeb.")
  end

  defp merge_module_deps(acc, [], _deps), do: acc

  defp merge_module_deps(acc, mods, deps) do
    Enum.reduce(mods, acc, fn mod, inner ->
      clean_deps = MapSet.delete(deps, mod)

      update_in(inner.dependencies[mod], fn
        nil -> clean_deps
        existing -> MapSet.union(existing, clean_deps)
      end)
    end)
  end

  # -- Reverse graph & hub-bounded BFS --

  defp build_reverse_adjacency(dependencies) do
    Enum.reduce(dependencies, %{}, fn {caller, targets}, acc ->
      Enum.reduce(targets, acc, fn target, inner ->
        Map.update(inner, target, MapSet.new([caller]), &MapSet.put(&1, caller))
      end)
    end)
  end

  defp union_direct(reverse_adj, mods) do
    Enum.reduce(mods, MapSet.new(), fn mod, acc ->
      MapSet.union(acc, Map.get(reverse_adj, mod, MapSet.new()))
    end)
  end

  defp bfs_reverse(reverse_adj, seed_mods) do
    seed_set = MapSet.new(seed_mods)
    queue = :queue.from_list(seed_mods)
    do_bfs(queue, seed_set, MapSet.new(), seed_set, reverse_adj)
  end

  defp do_bfs(queue, visited, discovered, seed_set, reverse_adj) do
    case :queue.out(queue) do
      {{:value, mod}, rest_queue} ->
        {next_queue, next_visited, next_discovered} =
          expand_node(mod, rest_queue, visited, discovered, seed_set, reverse_adj)

        do_bfs(next_queue, next_visited, next_discovered, seed_set, reverse_adj)

      {:empty, _} ->
        discovered
    end
  end

  defp expand_node(mod, rest_queue, visited, discovered, seed_set, reverse_adj) do
    if not MapSet.member?(seed_set, mod) and MapSet.member?(@dispatch_hubs, mod) do
      {rest_queue, visited, discovered}
    else
      neighbors = Map.get(reverse_adj, mod, MapSet.new())
      enqueue_neighbors(neighbors, rest_queue, visited, discovered)
    end
  end

  defp enqueue_neighbors(neighbors, queue, visited, discovered) do
    Enum.reduce(neighbors, {queue, visited, discovered}, fn dep, {q, vis, disc} ->
      if MapSet.member?(vis, dep) do
        {q, vis, disc}
      else
        {:queue.in(dep, q), MapSet.put(vis, dep), MapSet.put(disc, dep)}
      end
    end)
  end
end
