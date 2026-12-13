defmodule Volt.JS.Vendor do
  @moduledoc """
  Pre-bundle vendor (node_modules) dependencies for dev mode.

  Scans source files with `OXC.select/3`, identifies bare specifiers
  (non-relative, non-URL), resolves them through module directories, and
  bundles each into a single ESM file with `OXC.bundle/2`.

  CJS packages (e.g. React) are automatically converted to ESM during
  bundling. `process.env.NODE_ENV` is replaced with `"development"`
  so conditional CJS branches resolve correctly.

  Bundled files are cached on disk in `_build/volt/vendor/`.

  When a plugin resolves one of the packages itself, as the Svelte plugin does
  for its runtime, the pre-bundle is built from Volt's module graph instead,
  the way `mix volt.build` builds it: imports resolve through the plugins
  first, and package modules a plugin compiles, such as the `.svelte` files of
  a component library, are compiled. Rolldown then bundles the compiled
  modules into the same multi-entry pre-bundle, so packages and the
  application share one copy of the runtime. CSS such a module compiles to is
  added to the page when the module runs. See `Volt.Builder.compile_graph/2`.

  Vendor URLs carry a version, `?v=`, that browsers cache them under for
  good. It changes with the module directories, lockfiles and plugins, and
  with the generation of the pre-bundle: a hash over the signature of every
  package bundled, written beside the bundles. A package that changed in
  place, such as a linked one, is bundled again on the next pre-bundle, which
  gives every vendor module a new URL. One URL for all of them is deliberate:
  the bundles share chunks, and a browser mixing old and new ones would hold
  two instances of a chunk.
  """

  require Logger

  alias OXC.Bundle

  defp cache_dir do
    build_path = System.get_env("MIX_BUILD_PATH") || "_build"
    Volt.Paths.expand(Path.join(build_path, "volt/vendor"))
  end

  @generation_file "generation"
  @graph_file "graph"
  @on_demand_file "on-demand"
  @support_modules {:volt, "ts"}
  @define %{"process.env.NODE_ENV" => ~s("development")}

  defp context_dir(module_dirs, plugins, module_types),
    do: context_dir(browser_signature(module_dirs, plugins, module_types))

  defp context_dir(signature) when is_map(signature) do
    hash = :crypto.hash(:sha256, :erlang.term_to_binary(signature)) |> Base.encode16(case: :lower)
    Path.join(cache_dir(), hash)
  end

  @doc """
  Scan source files and pre-bundle any bare npm imports.

  Returns a map of `specifier → vendor_path` for import rewriting.

  ## Options

    * `:root` — source directory to scan
    * `:node_modules` — path to node_modules (default: auto-detect)
    * `:resolve_dirs` — additional package directories to resolve from
    * `:force` — rebuild even if cached (default: `false`)
  """
  @spec prebundle(keyword()) :: {:ok, %{String.t() => String.t()}} | {:error, term()}
  def prebundle(opts) do
    root = Keyword.fetch!(opts, :root)
    force = Keyword.get(opts, :force, false)
    node_modules = opts[:node_modules] || NPM.Resolution.PackageResolver.find_node_modules(root)
    module_dirs = module_dirs(node_modules, Keyword.get(opts, :resolve_dirs, []))

    plugins = Keyword.get(opts, :plugins, [])
    module_types = Keyword.get(opts, :module_types, %{})

    with {:ok, specifiers} <- scan_bare_imports(root, plugins),
         :ok <- ensure_cache_dir(module_dirs, plugins, module_types) do
      on_demand = read_on_demand(context_dir(module_dirs, plugins, module_types))

      specifiers =
        specifiers
        |> Enum.map(&Volt.PluginRunner.prebundle_alias(plugins, &1))
        |> Kernel.++(on_demand)
        |> Enum.uniq()

      prebundle_vendors(specifiers, module_dirs, force, plugins, module_types)
    end
  end

  @doc """
  Add a specifier the scan did not find to the pre-bundle built from the
  module graph, so the next `prebundle/1` bundles it with the others.

  A module that imports the Svelte runtime, bundled by itself, carries a copy
  of the runtime of its own. Imports the scan cannot see, such as those of a
  module a plugin loads, are first requested by the browser, and are then
  added to the multi-entry pre-bundle instead. They are kept beside the cache,
  so later pre-bundles include them from the start.

  Returns `:skip` when the pre-bundle is bundled from the packages on disk,
  where a package bundled on demand shares nothing with the others.
  """
  @spec include_on_demand(String.t(), keyword()) :: :ok | :skip
  def include_on_demand(specifier, opts) do
    {plugins, resolve_dirs, module_types} = normalize_on_demand_opts(opts)
    module_dirs = module_dirs(Keyword.get(opts, :node_modules), resolve_dirs)
    directory = context_dir(module_dirs, plugins, module_types)
    specifier = Volt.PluginRunner.prebundle_alias(plugins, specifier)

    if graph_context?(directory) or plugin_resolved?(specifier, module_dirs, plugins) do
      File.mkdir_p!(directory)

      specifiers = Enum.sort(Enum.uniq([specifier | read_on_demand(directory)]))

      File.write!(Path.join(directory, @on_demand_file), Enum.join(specifiers, "\n"))
      :ok
    else
      :skip
    end
  end

  defp read_on_demand(directory) do
    case File.read(Path.join(directory, @on_demand_file)) do
      {:ok, contents} -> String.split(contents, "\n", trim: true)
      {:error, _reason} -> []
    end
  end

  @doc """
  Bundle a single vendor specifier on demand.

  Used by the dev server when a `/@vendor/` request arrives for a
  specifier that wasn't caught by `prebundle/1` (e.g. transitive
  dependency, or newly added import).
  """
  @spec bundle_on_demand(String.t(), String.t() | nil, keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def bundle_on_demand(specifier, node_modules, opts \\ []) do
    {plugins, resolve_dirs, module_types} = normalize_on_demand_opts(opts)
    module_dirs = module_dirs(node_modules, resolve_dirs)
    ensure_cache_dir(module_dirs, plugins, module_types)
    specifier = Volt.PluginRunner.prebundle_alias(plugins, specifier)

    case bundle_vendor(specifier, module_dirs, false, plugins, module_types) do
      {:ok, path} -> File.read(path)
      {:error, _} = error -> error
    end
  end

  @doc """
  Get the URL path for a vendor module.
  """
  @spec vendor_url(String.t()) :: String.t()
  def vendor_url(specifier), do: "/@vendor/#{encode_specifier(specifier)}.js"

  @doc "Get the URL path for a vendor module with a cache-busting browser hash."
  @spec vendor_url(String.t(), keyword()) :: String.t()
  def vendor_url(specifier, opts) do
    specifier
    |> vendor_url()
    |> Volt.URL.append_query("v=#{browser_hash(opts)}")
  end

  @doc "Return whether a request browser hash matches the current optimized dependency state."
  @spec current_browser_hash?(String.t() | nil, keyword()) :: boolean()
  def current_browser_hash?(nil, _opts), do: true
  def current_browser_hash?(hash, opts), do: hash == browser_hash(opts)

  @doc """
  Return the current browser hash for optimized dependency requests.

  The hash covers the browser signature and the generation of the pre-bundle,
  so it changes when a package is bundled again.
  """
  @spec browser_hash(keyword()) :: String.t()
  def browser_hash(opts) do
    {plugins, resolve_dirs, module_types} = normalize_on_demand_opts(opts)
    node_modules = Keyword.get(opts, :node_modules)
    module_dirs = module_dirs(node_modules, resolve_dirs)
    signature = browser_signature(module_dirs, plugins, module_types)

    :crypto.hash(
      :sha256,
      :erlang.term_to_binary({signature, read_generation(context_dir(signature))})
    )
    |> Base.encode16(case: :lower)
    |> binary_part(0, 8)
  end

  @doc """
  Return the generation of the pre-bundle for `opts`: a hash over the cache
  signatures of the packages bundled, or `nil` before the first pre-bundle.
  """
  @spec generation(keyword()) :: String.t() | nil
  def generation(opts) when is_list(opts) do
    {plugins, resolve_dirs, module_types} = normalize_on_demand_opts(opts)
    node_modules = Keyword.get(opts, :node_modules)
    module_dirs = module_dirs(node_modules, resolve_dirs)
    read_generation(context_dir(module_dirs, plugins, module_types))
  end

  defp read_generation(context_dir) do
    case File.read(Path.join(context_dir, @generation_file)) do
      {:ok, generation} -> generation
      {:error, _reason} -> nil
    end
  end

  @doc """
  Read a pre-bundled vendor file by specifier.
  """
  @spec read(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def read(specifier), do: read(specifier, [])

  @doc "Read a pre-bundled vendor file when its cache signature matches the current options."
  @spec read(String.t(), keyword()) :: {:ok, String.t()} | {:error, :not_found}
  def read(specifier, opts) do
    {plugins, resolve_dirs, module_types} = normalize_on_demand_opts(opts)
    node_modules = Keyword.get(opts, :node_modules)
    module_dirs = module_dirs(node_modules, resolve_dirs)
    specifier = Volt.PluginRunner.prebundle_alias(plugins, specifier)

    if String.starts_with?(specifier, "chunks/") or
         cache_fresh?(specifier, module_dirs, plugins, module_types) do
      read_cached(specifier, context_dir(module_dirs, plugins, module_types))
    else
      {:error, :not_found}
    end
  end

  # ── Scanning ──────────────────────────────────────────────────────

  defp scan_bare_imports(root, plugins) do
    exts = Volt.JS.Extensions.scannable(plugins)
    source_files = collect_source_files(root, exts)

    specifiers =
      Enum.flat_map(source_files, fn file ->
        with {:ok, source} <- File.read(file),
             {:ok, imports} <- extract_imports(source, file, plugins) do
          Enum.filter(imports, &NPM.Resolution.PackageResolver.bare?/1)
        else
          _ -> []
        end
      end)

    specifiers = Enum.uniq(specifiers)
    {:ok, specifiers ++ Volt.PluginRunner.prebundle_include(plugins, source_files, specifiers)}
  end

  defp collect_source_files(dir, exts) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.flat_map(entries, &collect_source_entry(dir, &1, exts))

      {:error, _} ->
        []
    end
  end

  defp collect_source_entry(dir, entry, exts) do
    path = Path.join(dir, entry)

    cond do
      File.dir?(path) and entry in Volt.Paths.ignored_dirs() -> []
      File.dir?(path) -> collect_source_files(path, exts)
      Path.extname(entry) in exts -> [path]
      true -> []
    end
  end

  defp extract_imports(source, path, plugins) do
    case Volt.PluginRunner.extract_imports(plugins, path, source, []) do
      {:ok, %{imports: imports}} -> {:ok, Enum.map(imports, fn {_type, spec} -> spec end)}
      nil -> OXC.select(source, Path.basename(path), :import_specifiers)
      {:error, _} = error -> error
    end
  end

  # ── Bundling ──────────────────────────────────────────────────────

  defp prebundle_vendors([], _module_dirs, _force, _plugins, _module_types), do: {:ok, %{}}

  defp prebundle_vendors(specifiers, module_dirs, force, plugins, module_types) do
    # A bare import that resolves to no package, such as one a plugin or the
    # host page provides, is never written to the cache. Counting it as stale
    # would bundle every package again on each call.
    specifiers =
      Enum.filter(specifiers, &match?({:ok, _, _}, bundle_entry_for(&1, module_dirs, plugins)))

    vendor_map = Map.new(specifiers, &{&1, cache_path(&1, module_dirs, plugins, module_types)})

    if not force and Enum.all?(specifiers, &cache_fresh?(&1, module_dirs, plugins, module_types)) do
      {:ok, vendor_map}
    else
      with {:ok, bundled} = ok <-
             safe_bundle_vendors(specifiers, module_dirs, plugins, module_types, vendor_map) do
        Logger.debug("[Volt] Pre-bundled #{map_size(bundled)} vendor package(s)")
        ok
      end
    end
  end

  defp safe_bundle_vendors(specifiers, module_dirs, plugins, module_types, vendor_map) do
    bundle_vendors(specifiers, module_dirs, plugins, module_types, vendor_map)
  rescue
    exception ->
      Logger.debug(
        "[Volt] Vendor prebundle fell back to per-package bundling: #{Exception.message(exception)}"
      )

      fallback_bundle_vendors(specifiers, module_dirs, plugins, module_types)
  end

  defp bundle_vendors(specifiers, module_dirs, plugins, module_types, vendor_map) do
    entries =
      Enum.flat_map(specifiers, fn specifier ->
        case bundle_entry_for(specifier, module_dirs, plugins) do
          {:ok, specifier, entry} -> [{specifier, entry}]
          {:error, _} -> []
        end
      end)

    case entries do
      [] ->
        {:ok, %{}}

      entries ->
        if graph?(entries, module_dirs, plugins) do
          run_graph_bundle(entries, specifiers, module_dirs, plugins, module_types, vendor_map)
        else
          run_vendor_bundle(entries, specifiers, module_dirs, plugins, module_types, vendor_map)
        end
    end
  end

  # A plugin that resolves a package itself, as Svelte does for its runtime,
  # means the package is not the one Rolldown would find in the module
  # directories, and the modules that import it may need the plugin to compile
  # them. The pre-bundle is then built from Volt's module graph, as
  # `mix volt.build` builds it: plugins resolve imports and compile package
  # modules, such as `.svelte` files, and Rolldown bundles the compiled code.
  defp graph?(entries, module_dirs, plugins) do
    Enum.any?(entries, fn {specifier, _entry} ->
      plugin_resolved?(specifier, module_dirs, plugins)
    end)
  end

  defp plugin_resolved?(specifier, module_dirs, plugins),
    do: match?({:ok, _path}, plugin_entry(specifier, module_dirs, plugins))

  # A plugin may resolve a package to a file of its own, as Svelte's does for
  # its runtime, or to a module it loads itself, such as one that re-exports
  # only the parts of a package the application uses. The build bundles
  # either; a module the plugin loads stands for the package only when the
  # specifier names an installed package, so `virtual:` modules stay out.
  defp plugin_entry(specifier, module_dirs, plugins) do
    case Volt.PluginRunner.resolve(plugins, specifier, nil) do
      {:ok, path} ->
        cond do
          Path.type(path) == :absolute ->
            if File.regular?(path), do: {:ok, path}, else: :error

          installed_package?(specifier, module_dirs) and
              Volt.PluginRunner.load(plugins, path) != nil ->
            {:ok, path}

          true ->
            :error
        end

      _other ->
        :error
    end
  end

  @doc """
  Return whether `specifier` names a package installed in the module
  directories of `opts`, `:node_modules` and `:resolve_dirs`.
  """
  @spec package?(String.t(), keyword()) :: boolean()
  def package?(specifier, opts) do
    installed_package?(
      specifier,
      module_dirs(Keyword.get(opts, :node_modules), Keyword.get(opts, :resolve_dirs, []))
    )
  end

  defp installed_package?(specifier, module_dirs) do
    if NPM.Resolution.PackageResolver.bare?(specifier) do
      {package_name, _subpath} = split_specifier(specifier)
      Enum.any?(module_dirs, &File.dir?(Path.join(&1, package_name)))
    else
      false
    end
  end

  defp run_graph_bundle(entries, specifiers, module_dirs, plugins, module_types, vendor_map) do
    directory = context_dir(module_dirs, plugins, module_types)

    entries =
      Enum.map(entries, fn {specifier, entry} ->
        {specifier, entry_path(specifier, entry, directory)}
      end)

    paths = entries |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    result =
      with {:ok, graph} <- compile_graph(paths, module_dirs, plugins, module_types, directory) do
        Bundle.new()
        |> Bundle.entries(
          Enum.map(entries, fn {specifier, path} ->
            {encode_specifier(specifier), Map.fetch!(graph.entries, path)}
          end)
        )
        |> Bundle.files(graph_files(graph))
        |> Bundle.outdir(directory)
        |> vendor_output(module_types)
        |> Bundle.run()
      end

    case result do
      {:ok, _result} ->
        bundled_specifiers = Enum.map(entries, &elem(&1, 0))
        File.write!(Path.join(directory, @graph_file), "")
        write_vendor_cache_metadata(bundled_specifiers, module_dirs, plugins, module_types)
        {:ok, Map.take(vendor_map, bundled_specifiers)}

      {:error, reason} ->
        Logger.warning(
          "[Volt] Pre-bundling through the module graph failed, bundling each package " <>
            "on its own: #{inspect(reason)}"
        )

        fallback_bundle_vendors(specifiers, module_dirs, plugins, module_types)
    end
  end

  defp entry_path(specifier, %{source: source, import: filename}, directory) do
    {:ok, path, _dir} = synthetic_prebundle_entry(specifier, filename, source, directory)
    path
  end

  defp entry_path(_specifier, %{import: path}, _directory), do: path

  defp compile_graph(paths, module_dirs, plugins, module_types, directory) do
    Volt.Builder.compile_graph(paths,
      plugins: plugins,
      node_modules: List.first(module_dirs),
      resolve_dirs: Enum.drop(module_dirs, 1),
      module_types: module_types,
      mode: "development",
      define: @define,
      root: directory
    )
  end

  defp graph_context?(directory), do: File.regular?(Path.join(directory, @graph_file))

  # A pre-bundle has no stylesheet, so a module that compiles to CSS as well
  # as JavaScript, such as a Svelte component, adds its CSS to the page.
  defp graph_files(%Volt.Builder.Graph{files: files, styles: styles}) do
    Enum.map(files, fn {label, code} ->
      case styles do
        %{^label => css} ->
          style =
            Volt.Priv.js!(@support_modules, "client/templates/vendor-style.ts",
              id: label,
              css: css
            )

          {label, code <> "\n" <> style}

        _styles ->
          {label, code}
      end
    end)
  end

  defp vendor_output(bundle, module_types) do
    bundle
    |> Bundle.format(:esm)
    |> Bundle.transform(define: @define, module_types: module_types)
    |> Bundle.output(
      entry_file_names: "[name].js",
      chunk_file_names: "chunks/[name]-[hash].js",
      exports: :named,
      preserve_entry_signatures: :strict
    )
  end

  defp run_vendor_bundle(entries, specifiers, module_dirs, plugins, module_types, vendor_map) do
    bundled_specifiers = Enum.map(entries, fn {specifier, _entry} -> specifier end)
    bundle_entries = Enum.map(entries, fn {_specifier, entry} -> entry end)

    bundle =
      Bundle.new()
      |> Bundle.entries(bundle_entries)
      |> Bundle.cwd(project_root(module_dirs))
      |> Bundle.outdir(context_dir(module_dirs, plugins, module_types))
      |> Bundle.resolve(
        conditions: Volt.JS.Resolution.browser_conditions(),
        modules: module_dirs
      )
      |> vendor_output(module_types)

    case Bundle.run(bundle) do
      {:ok, _result} ->
        File.rm(Path.join(context_dir(module_dirs, plugins, module_types), @graph_file))
        write_vendor_cache_metadata(bundled_specifiers, module_dirs, plugins, module_types)
        {:ok, Map.take(vendor_map, bundled_specifiers)}

      {:error, errors} ->
        Logger.debug("[Volt] Vendor multi-entry prebundle failed: #{inspect(errors)}")
        fallback_bundle_vendors(specifiers, module_dirs, plugins, module_types)
    end
  end

  defp write_vendor_cache_metadata(specifiers, module_dirs, plugins, module_types) do
    Enum.each(specifiers, fn specifier ->
      if File.regular?(cache_path(specifier, module_dirs, plugins, module_types)) do
        File.write!(
          cache_meta_path(specifier, module_dirs, plugins, module_types),
          cache_signature(specifier, module_dirs, plugins, module_types)
        )
      end
    end)

    write_generation!(context_dir(module_dirs, plugins, module_types))
  end

  # The generation is a hash over every package's cache signature, so it
  # changes whenever a package was bundled again, and the vendor URLs with it.
  defp write_generation!(context_dir) do
    signatures =
      context_dir
      |> Path.join("*.meta")
      |> Path.wildcard()
      |> Enum.sort()
      |> Enum.map(&File.read!/1)

    generation =
      :crypto.hash(:sha256, :erlang.term_to_binary(signatures)) |> Base.encode16(case: :lower)

    File.write!(Path.join(context_dir, @generation_file), generation)
  end

  defp fallback_bundle_vendors(specifiers, module_dirs, plugins, module_types) do
    specifiers
    |> Enum.reduce(%{}, fn specifier, acc ->
      case bundle_vendor(specifier, module_dirs, false, plugins, module_types) do
        {:ok, path} -> Map.put(acc, specifier, path)
        {:error, _} -> acc
      end
    end)
    |> then(&{:ok, &1})
  end

  defp bundle_entry_for(specifier, module_dirs, plugins) do
    case Volt.PluginRunner.prebundle_entry(plugins, specifier) do
      {:source, filename, source} ->
        {:ok, specifier, %{name: encode_specifier(specifier), import: filename, source: source}}

      {:proxy, filename, _opts} = entry ->
        {:ok, specifier,
         %{
           name: encode_specifier(specifier),
           import: filename,
           source: Volt.JS.PrebundleEntry.source(entry)
         }}

      nil ->
        case resolve_entry(specifier, module_dirs, plugins) do
          {:ok, entry_path} ->
            {:ok, specifier, %{name: encode_specifier(specifier), import: entry_path}}

          :error ->
            {:error, {:not_found, specifier}}
        end
    end
  end

  defp bundle_vendor(specifier, module_dirs, force, plugins, module_types) do
    path = cache_path(specifier, module_dirs, plugins, module_types)

    if not force and File.regular?(path) and
         cache_fresh?(specifier, module_dirs, plugins, module_types) do
      {:ok, path}
    else
      do_bundle_vendor(specifier, module_dirs, path, plugins, module_types)
    end
  end

  defp do_bundle_vendor(specifier, module_dirs, output_path, plugins, module_types) do
    directory = context_dir(module_dirs, plugins, module_types)
    graph? = graph_context?(directory) or plugin_resolved?(specifier, module_dirs, plugins)

    with {:ok, entry_path, project_root} <-
           prebundle_entry(specifier, module_dirs, plugins, module_types),
         {:ok, input, opts} <-
           single_bundle_input(
             graph?,
             entry_path,
             project_root,
             module_dirs,
             plugins,
             module_types
           ),
         {:ok, result} <-
           OXC.bundle(
             input,
             [
               format: :esm,
               define: @define,
               module_types: module_types,
               exports: :named,
               preserve_entry_signatures: :strict
             ] ++ opts
           ) do
      write_cache_files!(
        output_path,
        extract_code(result),
        specifier,
        module_dirs,
        plugins,
        module_types
      )

      {:ok, output_path}
    else
      :error -> {:error, {:not_found, specifier}}
      {:error, _} = error -> error
    end
  end

  defp single_bundle_input(true, entry_path, _project_root, module_dirs, plugins, module_types) do
    directory = context_dir(module_dirs, plugins, module_types)

    with {:ok, graph} <-
           compile_graph([entry_path], module_dirs, plugins, module_types, directory) do
      {:ok, graph_files(graph), entry: Map.fetch!(graph.entries, entry_path)}
    end
  end

  defp single_bundle_input(false, entry_path, project_root, module_dirs, _plugins, _types) do
    {:ok, entry_path,
     cwd: project_root, conditions: Volt.JS.Resolution.browser_conditions(), modules: module_dirs}
  end

  defp prebundle_entry(specifier, module_dirs, plugins, module_types) do
    case Volt.PluginRunner.prebundle_entry(plugins, specifier) do
      {:source, filename, source} ->
        synthetic_prebundle_entry(
          specifier,
          filename,
          source,
          context_dir(module_dirs, plugins, module_types)
        )

      {:proxy, filename, _opts} = entry ->
        synthetic_prebundle_entry(
          specifier,
          filename,
          Volt.JS.PrebundleEntry.source(entry),
          context_dir(module_dirs, plugins, module_types)
        )

      nil ->
        if Volt.JS.Specifier.oxc_runtime_helper?(specifier) do
          # The bundler supplies these helpers, so the entry only has to name
          # one; the package does not need to be installed.
          synthetic_prebundle_entry(
            specifier,
            "helper.js",
            ~s(export { default } from #{Jason.encode!(specifier)};\n),
            context_dir(module_dirs, plugins, module_types)
          )
        else
          package_prebundle_entry(specifier, module_dirs, plugins)
        end
    end
  end

  defp synthetic_prebundle_entry(specifier, filename, source, directory) do
    dir = Path.expand(Path.join([directory, "entries", encode_specifier(specifier)]))
    path = Path.join(dir, filename)
    File.mkdir_p!(dir)
    File.write!(path, source)
    {:ok, path, dir}
  end

  defp package_prebundle_entry(specifier, module_dirs, plugins) do
    case resolve_entry(specifier, module_dirs, plugins) do
      {:ok, entry_path} -> {:ok, entry_path, package_project_root(entry_path, module_dirs)}
      :error -> :error
    end
  end

  defp package_project_root(entry_path, module_dirs) do
    entry_path
    |> Path.dirname()
    |> NPM.Resolution.PackageResolver.nearest_package()
    |> case do
      {:ok, package_dir, _package} -> Path.dirname(package_dir)
      :error -> project_root(module_dirs)
    end
  end

  # ── Helpers ───────────────────────────────────────────────────────

  defp extract_code(result) when is_binary(result), do: result
  defp extract_code(%{code: code}), do: code

  # A plugin's resolution wins, as it does in the build.
  defp resolve_entry(specifier, module_dirs, plugins) do
    case plugin_entry(specifier, module_dirs, plugins) do
      {:ok, _path} = ok -> ok
      :error -> resolve_package_entry(specifier, module_dirs)
    end
  end

  defp resolve_package_entry(specifier, module_dirs) do
    Enum.find_value(module_dirs, :error, fn module_dir ->
      result =
        with :error <- resolve_from_node_modules(specifier, module_dir) do
          resolve_from_module_dir(specifier, module_dir)
        else
          {:ok, _path} = ok -> ok
        end

      case result do
        {:ok, _path} = ok -> ok
        :error -> nil
      end
    end)
  end

  defp resolve_from_node_modules(specifier, module_dir) do
    NPM.Resolution.PackageResolver.resolve(specifier, module_dir,
      extensions: Volt.JS.Extensions.resolvable(),
      conditions: Volt.JS.Resolution.browser_conditions()
    )
  end

  defp resolve_from_module_dir(specifier, module_dir) do
    {package_name, subpath} = split_specifier(specifier)
    package_dir = Path.join(module_dir, package_name)

    if File.dir?(package_dir) do
      extensions = Volt.JS.Extensions.resolvable()

      case NPM.Resolution.PackageResolver.resolve_entry(package_dir,
             subpath: subpath || ".",
             extensions: extensions,
             conditions: Volt.JS.Resolution.browser_conditions()
           ) do
        {:ok, _path} = ok -> ok
        :error -> resolve_module_dir_subpath(package_dir, subpath || ".", extensions)
      end
    else
      :error
    end
  end

  defp resolve_module_dir_subpath(package_dir, subpath, extensions) do
    path =
      subpath
      |> String.trim_leading("./")
      |> then(&Path.join(package_dir, &1))

    resolve_file_or_directory(path, extensions)
  end

  defp resolve_file_or_directory(path, extensions) do
    cond do
      File.regular?(path) ->
        {:ok, path}

      match = resolve_with_extensions(path, extensions) ->
        {:ok, match}

      File.dir?(path) ->
        resolve_with_extensions(Path.join(path, "index"), extensions)
        |> case do
          nil -> :error
          match -> {:ok, match}
        end

      true ->
        :error
    end
  end

  defp resolve_with_extensions(path, extensions) do
    Enum.find(extensions, &File.regular?(path <> &1))
    |> case do
      nil -> nil
      extension -> path <> extension
    end
  end

  defp split_specifier("@" <> rest = specifier) do
    case String.split(rest, "/", parts: 3) do
      [_scope, _name] -> {specifier, nil}
      [scope, name, subpath] -> {"@#{scope}/#{name}", "./#{subpath}"}
    end
  end

  defp split_specifier(specifier) do
    case String.split(specifier, "/", parts: 2) do
      [name] -> {name, nil}
      [name, subpath] -> {name, "./#{subpath}"}
    end
  end

  defp normalize_on_demand_opts(opts) do
    if Keyword.keyword?(opts) do
      {Keyword.get(opts, :plugins, []), Keyword.get(opts, :resolve_dirs, []),
       Keyword.get(opts, :module_types, %{})}
    else
      {opts, [], %{}}
    end
  end

  defp module_dirs(node_modules, resolve_dirs) do
    [node_modules | List.wrap(resolve_dirs)]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Path.expand/1)
    |> Enum.uniq()
  end

  defp project_root([module_dir | _]), do: Path.dirname(module_dir)
  defp project_root([]), do: Volt.Paths.root()

  defp ensure_cache_dir(module_dirs, plugins, module_types) do
    File.mkdir_p!(context_dir(module_dirs, plugins, module_types))
    :ok
  end

  defp read_cached("chunks/" <> _ = specifier, directory) do
    Path.join(directory, specifier <> ".js")
    |> File.read()
    |> case do
      {:ok, _} = ok -> ok
      {:error, _} -> {:error, :not_found}
    end
  end

  defp read_cached(specifier, directory) do
    directory
    |> Path.join(encode_specifier(specifier) <> ".js")
    |> File.read()
    |> case do
      {:ok, _} = ok -> ok
      {:error, _} -> {:error, :not_found}
    end
  end

  defp cache_fresh?(specifier, module_dirs, plugins, module_types) do
    File.regular?(cache_path(specifier, module_dirs, plugins, module_types)) and
      File.read(cache_meta_path(specifier, module_dirs, plugins, module_types)) ==
        {:ok, cache_signature(specifier, module_dirs, plugins, module_types)}
  end

  defp write_cache_files!(output_path, code, specifier, module_dirs, plugins, module_types) do
    meta_path = cache_meta_path(specifier, module_dirs, plugins, module_types)
    nonce = System.unique_integer([:positive])
    tmp_output = "#{output_path}.#{nonce}.tmp"
    tmp_meta = "#{meta_path}.#{nonce}.tmp"

    try do
      File.write!(tmp_output, code)
      File.write!(tmp_meta, cache_signature(specifier, module_dirs, plugins, module_types))
      File.rename!(tmp_output, output_path)
      File.rename!(tmp_meta, meta_path)
    after
      File.rm(tmp_output)
      File.rm(tmp_meta)
    end
  end

  defp cache_signature(specifier, module_dirs, plugins, module_types) do
    :crypto.hash(
      :sha256,
      :erlang.term_to_binary(signature_terms(specifier, module_dirs, plugins, module_types))
    )
    |> Base.encode16(case: :lower)
  end

  defp signature_terms(specifier, module_dirs, plugins, module_types) do
    browser_signature(module_dirs, plugins, module_types)
    |> Map.put(:specifier, specifier)
    |> Map.put(:plugins, Enum.map(plugins, &plugin_signature(&1, specifier)))
    |> Map.put(:package, package_signature(specifier, module_dirs, plugins))
  end

  defp browser_signature(module_dirs, plugins, module_types) do
    %{
      lockfiles: lockfile_signature(module_dirs),
      module_dirs: module_dirs,
      module_types: module_types,
      plugins: Enum.map(plugins, &base_plugin_signature/1)
    }
  end

  defp base_plugin_signature({module, opts}), do: {module, opts}
  defp base_plugin_signature(module), do: module

  defp plugin_signature({module, opts}, specifier),
    do: {module, opts, plugin_entry_signature(module, specifier)}

  defp plugin_signature(module, specifier),
    do: {module, plugin_entry_signature(module, specifier)}

  defp plugin_entry_signature(module, specifier) do
    if function_exported?(module, :prebundle_entry, 1) do
      module.prebundle_entry(specifier)
    end
  end

  defp package_signature(specifier, module_dirs, plugins) do
    case resolve_entry(specifier, module_dirs, plugins) do
      {:ok, entry_path} ->
        if File.regular?(entry_path) do
          {entry_path, file_signature(entry_path), package_json_signature(entry_path)}
        else
          # A module a plugin loads changes with what the plugin returns.
          {entry_path, plugin_module_signature(entry_path, plugins)}
        end

      :error ->
        :error
    end
  end

  defp plugin_module_signature(id, plugins) do
    case Volt.PluginRunner.load(plugins, id) do
      {:ok, source, _content_type} -> :crypto.hash(:sha256, source)
      {:ok, source} -> :crypto.hash(:sha256, source)
      nil -> nil
    end
  end

  defp package_json_signature(entry_path) do
    entry_path
    |> Path.dirname()
    |> NPM.Resolution.PackageResolver.nearest_package()
    |> case do
      {:ok, package_dir, _package} -> file_signature(Path.join(package_dir, "package.json"))
      :error -> nil
    end
  end

  @lockfiles ~w(npm.lock package-lock.json pnpm-lock.yaml yarn.lock bun.lock bun.lockb)

  defp lockfile_signature(module_dirs) do
    module_dirs
    |> lockfile_roots()
    |> Enum.flat_map(&lockfiles_in/1)
  end

  defp lockfile_roots([]), do: [Volt.Paths.root()]

  defp lockfile_roots(module_dirs) do
    module_dirs
    |> Enum.map(&Path.dirname/1)
    |> Kernel.++([Volt.Paths.root()])
    |> Enum.uniq()
  end

  # Package managers write lockfiles, which can run to megabytes, so their
  # size and modification time stand in for their contents. The hash is
  # computed on every vendor import and every request of a compiled module.
  defp lockfiles_in(root) do
    Enum.flat_map(@lockfiles, fn name ->
      path = Path.join(root, name)

      case File.stat(path, time: :posix) do
        {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} -> [{path, size, mtime}]
        _other -> []
      end
    end)
  end

  defp file_signature(path) do
    case File.read(path) do
      {:ok, contents} -> :crypto.hash(:sha256, contents) |> Base.encode16(case: :lower)
      {:error, _} -> nil
    end
  end

  defp cache_path(specifier, module_dirs, plugins, module_types) do
    Path.join(
      context_dir(module_dirs, plugins, module_types),
      encode_specifier(specifier) <> ".js"
    )
  end

  defp cache_meta_path(specifier, module_dirs, plugins, module_types),
    do: cache_path(specifier, module_dirs, plugins, module_types) <> ".meta"

  @doc "Encode a specifier for use in URLs (escaping @ and /)."
  def encode_specifier(specifier) do
    specifier
    |> String.replace("@", "__at__")
    |> String.replace("/", "__slash__")
  end

  @doc "Decode a URL-safe specifier back to its original form."
  def decode_specifier(encoded) do
    encoded
    |> String.replace("__slash__", "/")
    |> String.replace("__at__", "@")
  end
end
