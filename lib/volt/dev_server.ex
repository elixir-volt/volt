defmodule Volt.DevServer do
  @moduledoc """
  Plug that serves compiled frontend assets in development.

  Serves individual ESM modules — each `.ts`, `.vue`, `.jsx` file gets
  its own URL under the configured prefix. Import specifiers are rewritten
  so the browser can resolve the full module graph:

    * Relative imports (`./utils`) → `/assets/utils.ts`
    * Bare imports (`vue`) → `/@vendor/vue.js` (pre-bundled)
    * Alias imports (`@/utils`) → `/assets/utils.ts`

  Each module includes an `import.meta.hot` runtime for HMR support.

  ## Options

    * `:root` — source directory (required, e.g. `"assets/src"`)
    * `:prefix` — URL prefix to intercept (default: `"/assets"`)
    * `:target` — JS downlevel target (e.g. `:es2020`)
    * `:import_source` — JSX import source (e.g. `"vue"`)
    * `:vapor` — use Vue Vapor mode (default: `false`)
    * `:document` — a function, or `{module, function, args}`, called with a
      page's path, followed by `args`, to render the HTML a request for it is
      answered with. With
      it and the server's `:morph` setting, Volt compares renders for each open
      page itself; see the HMR guide.
    * `:watch` — start the supervised file watcher on the first request (default: `true`)

  ## Example

      plug Volt.DevServer,
        root: "assets/src",
        prefix: "/assets",
        target: :es2020
  """

  require Logger

  alias Plug.Conn
  alias Volt.{Config, Paths, URL}
  alias Volt.JS.Vendor

  @support_modules {:volt, "ts"}
  @runtime_rewrites %{"../hmr" => "/@volt/client.js"}

  @behaviour Plug

  @impl true
  def init(opts) do
    profile = Keyword.get(opts, :profile)
    build_opts = Keyword.delete(opts, :profile)
    config = Config.build(profile, build_opts)
    server_config = Config.server(profile, build_opts)

    root = Keyword.get(opts, :root) || to_string(config.root)
    expanded_root = Paths.expand(root)

    node_modules = NPM.Resolution.PackageResolver.find_node_modules(expanded_root)
    plugins = config.plugins
    module_types = config.module_types
    tailwind_config = Config.tailwind(profile)

    tailwind_root =
      if Volt.Config.Tailwind.enabled?(tailwind_config),
        do: Volt.Config.Tailwind.new(tailwind_config)

    session =
      if server_config.watch do
        Volt.Dev.session_identity(
          root: expanded_root,
          id: profile || :default,
          session: Keyword.get(opts, :session, :default)
        )
      else
        Keyword.get(opts, :session, :default)
      end

    # A watcher says when sources change, so the scan can wait for that.
    watched? = server_config.watch or not is_nil(Keyword.get(opts, :session_supervisor))

    prebundle_vendor(
      [
        root: expanded_root,
        node_modules: node_modules,
        plugins: plugins,
        resolve_dirs: config.resolve_dirs,
        module_types: module_types
      ],
      watched?
    )

    watcher_opts =
      if server_config.watch and is_nil(Keyword.get(opts, :session_supervisor)) do
        watch_dirs =
          if tailwind_root && server_config.watch_dirs == [] do
            [Paths.lib()]
          else
            server_config.watch_dirs
          end

        [
          id: profile || :default,
          session: session,
          root: expanded_root,
          watch_dirs: watch_dirs,
          reload_dirs: server_config.reload_dirs,
          watch_ignored: server_config.watch_ignored,
          tailwind_key: tailwind_key(profile, tailwind_root),
          tailwind: not is_nil(tailwind_root),
          tailwind_css: tailwind_root && tailwind_root.css,
          tailwind_name: tailwind_root && tailwind_root.name,
          tailwind_sources: tailwind_root && tailwind_root.sources,
          tailwind_url: tailwind_root && tailwind_root.dev_url,
          tailwind_outdir: Path.join(to_string(config.outdir), "css"),
          target: config.target,
          import_source: config.import_source,
          vapor: config.vapor,
          custom_renderer: config.custom_renderer,
          plugins: plugins,
          aliases: config.aliases,
          resolve_dirs: config.resolve_dirs,
          module_types: module_types,
          define:
            Volt.Env.define(
              mode: "development",
              root: Paths.root(),
              env_prefix: config.env_prefix
            )
        ]
      end

    %Volt.DevServer.Config{
      root: expanded_root,
      public_dir: Volt.PublicDir.resolve(config.public_dir),
      prefix: server_config.prefix,
      target: to_string(config.target),
      import_source: to_string(config.import_source),
      vapor: config.vapor,
      custom_renderer: config.custom_renderer,
      plugins: plugins,
      aliases: config.aliases,
      node_modules: node_modules,
      resolve_dirs: config.resolve_dirs,
      module_types: module_types,
      define:
        Volt.Env.define(
          mode: "development",
          root: Paths.root(),
          env_prefix: config.env_prefix
        ),
      hmr_timeout: server_config.hmr_timeout,
      morph: server_config.morph,
      document: Keyword.get(opts, :document),
      stylesheet_url: tailwind_root && tailwind_root.dev_url,
      stylesheet_source: tailwind_root && tailwind_root.css,
      session_supervisor: Keyword.get(opts, :session_supervisor),
      tables: Keyword.get(opts, :tables),
      session: session,
      watcher_opts: watcher_opts
    }
  end

  defp stylesheet_for_generation(%{stylesheet_worker: worker}) when is_pid(worker) do
    Volt.Tailwind.Worker.stylesheet(worker)
  catch
    :exit, {:noproc, _} -> {:error, :session_restarting}
    :exit, {:normal, _} -> {:error, :session_restarting}
    :exit, {:shutdown, _} -> {:error, :session_restarting}
  end

  defp stylesheet_for_generation(_tables), do: {:error, :not_built}

  defp tailwind_key(_profile, nil), do: nil
  defp tailwind_key(profile, root), do: {:profile, profile || :default, root.css || root.name}

  @impl true
  def call(conn, %{session_supervisor: supervisor} = config) when not is_nil(supervisor) do
    case Volt.Dev.Session.Supervisor.tables(supervisor) do
      %Volt.Dev.Session.Tables{} = tables ->
        call_generation(conn, config, tables)

      {:error, :session_restarting} ->
        conn |> Conn.send_resp(503, "Development session is restarting") |> Conn.halt()
    end
  end

  def call(conn, %{session: session, watcher_opts: opts} = config)
      when session != :default and is_list(opts) do
    with {:ok, _watcher} <- Volt.Dev.start(opts),
         %Volt.Dev.Session.Tables{} = tables <- Volt.Dev.tables(session) do
      call_generation(conn, config, tables)
    else
      {:error, reason} ->
        session_unavailable(conn, reason)
    end
  end

  def call(conn, %{session: session, tables: nil} = config) when session != :default do
    case Volt.Dev.tables(session) do
      %Volt.Dev.Session.Tables{} = tables ->
        call_generation(conn, config, tables)

      {:error, reason} ->
        session_unavailable(conn, reason)
    end
  end

  def call(conn, %{tables: %Volt.Dev.Session.Tables{} = tables} = config) do
    call_generation(conn, config, tables)
  end

  def call(conn, config) do
    Volt.Dev.ensure_watcher(config.watcher_opts)
    do_call(conn, config)
  end

  defp session_unavailable(conn, reason) do
    message = "Development session is unavailable: #{session_error(reason)}"
    Logger.error("[Volt] " <> message)
    conn |> Conn.send_resp(503, message) |> Conn.halt()
  end

  defp session_error(:session_configuration_conflict) do
    "a Volt watcher is already running for this asset root with different options. " <>
      "`plug Volt.DevServer` starts its own watcher, so remove any " <>
      "`Mix.Tasks.Volt.Dev` entry from the endpoint's `:watchers` in config/dev.exs."
  end

  defp session_error(reason), do: inspect(reason)

  defp call_generation(conn, config, tables) do
    do_call(conn, %{config | tables: tables})
  rescue
    error in ArgumentError ->
      case __STACKTRACE__ do
        [{:ets, _operation, [table | _], _} | _]
        when table in [
               tables.cache,
               tables.imports,
               tables.globs,
               tables.styles,
               tables.modules,
               tables.assets
             ] ->
          if :ets.info(table) == :undefined do
            conn
            |> Conn.send_resp(503, "Development session restarted; retry the request")
            |> Conn.halt()
          else
            reraise error, __STACKTRACE__
          end

        _ ->
          reraise error, __STACKTRACE__
      end
  end

  defp do_call(
         %Conn{request_path: path, method: method} = conn,
         %{stylesheet_url: path, tables: %Volt.Dev.Session.Tables{}} = config
       )
       when is_binary(path) and method in ["GET", "HEAD"] do
    result =
      with {:ok, css} <- stylesheet_for_generation(config.tables) do
        Volt.CSS.AssetURLRewriter.rewrite_dev(
          css,
          config.stylesheet_source,
          config.root,
          config.prefix,
          grant_asset: &Volt.Dev.Assets.register(&1, config.tables)
        )
      end

    case result do
      {:ok, css} ->
        conn
        |> Conn.put_resp_content_type("text/css")
        |> Conn.put_resp_header("cache-control", "no-store")
        |> Conn.send_resp(200, if(method == "HEAD", do: "", else: css))
        |> Conn.halt()

      {:error, _} ->
        conn |> Conn.send_resp(503, "Stylesheet is not ready") |> Conn.halt()
    end
  end

  defp do_call(%Conn{request_path: "/@volt/assets/" <> id, method: method} = conn, config)
       when method in ["GET", "HEAD"] do
    case Volt.Dev.Assets.fetch(id, config.tables || config.session) do
      {:ok, path} ->
        if File.regular?(path) do
          if method == "HEAD" do
            conn
            |> Conn.put_resp_content_type(Volt.Assets.mime_type(path))
            |> Conn.send_resp(200, "")
            |> Conn.halt()
          else
            serve_public(conn, path)
          end
        else
          conn |> Conn.send_resp(404, "Asset not found") |> Conn.halt()
        end

      :error ->
        conn |> Conn.send_resp(404, "Asset not registered for this session") |> Conn.halt()
    end
  end

  defp do_call(%Conn{request_path: "/@volt/ws"} = conn, config) do
    conn
    |> WebSockAdapter.upgrade(
      Volt.HMR.Socket,
      [session: config.session, document: config.document, morph: config.morph],
      timeout: config.hmr_timeout
    )
    |> Conn.halt()
  end

  defp do_call(%Conn{request_path: "/@volt/client.js"} = conn, config) do
    heartbeat_interval = max(div(config.hmr_timeout, 2), 1_000)
    client = client_module!(heartbeat_interval)

    conn
    |> Conn.put_resp_content_type(Volt.MIME.javascript())
    |> Conn.put_resp_header("cache-control", "no-cache, no-store, must-revalidate")
    |> Conn.send_resp(200, client)
    |> Conn.halt()
  end

  defp do_call(%Conn{request_path: "/@volt/virtual/" <> encoded_id} = conn, config) do
    id = Vendor.decode_specifier(encoded_id)
    serve_virtual(conn, id, config)
  end

  defp do_call(%Conn{method: "POST", request_path: "/@volt/console"} = conn, _config) do
    {:ok, body, conn} = Conn.read_body(conn)
    Volt.Dev.ConsoleForwarder.log(body)

    conn
    |> Conn.send_resp(204, "")
    |> Conn.halt()
  end

  defp do_call(%Conn{request_path: "/@vendor/" <> specifier_js} = conn, config) do
    conn = Conn.fetch_query_params(conn)
    specifier = specifier_js |> String.trim_trailing(".js") |> Vendor.decode_specifier()

    case serve_vendor(specifier, config, conn.query_params["v"]) do
      {:ok, code} ->
        conn
        |> Conn.put_resp_content_type(Volt.MIME.javascript())
        |> Conn.put_resp_header("cache-control", "max-age=31536000, immutable")
        |> Conn.send_resp(200, code)
        |> Conn.halt()

      {:error, :outdated} ->
        conn
        |> Conn.put_resp_content_type(Volt.MIME.javascript())
        |> Conn.send_resp(504, "// outdated optimized dependency: #{specifier}")
        |> Conn.halt()

      {:error, _} ->
        conn
        |> Conn.send_resp(404, "// vendor module not found: #{specifier}")
        |> Conn.halt()
    end
  end

  defp do_call(%Conn{request_path: request_path} = conn, config) do
    prefix = config.prefix

    case Volt.PublicDir.lookup(config.public_dir, request_path) do
      public_path when is_binary(public_path) ->
        serve_public(conn, public_path)

      nil ->
        case strip_prefix(request_path, prefix) do
          {:ok, relative} ->
            serve(conn, relative, config)

          :no_match ->
            Volt.DevServer.ClientTag.register(conn, config.morph,
              keep_for: document_session(config)
            )
        end
    end
  end

  # Served HTML is kept only when a page's websocket process will compare renders.
  defp document_session(%{document: document, morph: morph, session: session})
       when not is_nil(document) and morph != false,
       do: session

  defp document_session(_config), do: nil

  defp serve_virtual(conn, id, config) do
    case Volt.PluginRunner.load(config.plugins, id) do
      {:ok, source, content_type} ->
        compile_and_serve_virtual(conn, id, source, content_type, config)

      {:ok, source} ->
        compile_and_serve_virtual(conn, id, source, nil, config)

      nil ->
        conn
        |> Conn.put_resp_content_type(Volt.MIME.javascript())
        |> Conn.send_resp(404, "// virtual module not found: #{id}")
        |> Conn.halt()
    end
  end

  defp compile_and_serve_virtual(conn, id, source, content_type, config) do
    case Volt.Pipeline.compile(id, source, pipeline_opts(config, id)) do
      {:ok, result} ->
        Volt.HMR.clear_error(id, session: config.session)
        content_type = content_type || Volt.MIME.javascript()
        mod_url = virtual_url(id)
        code = code_for_request(result, mod_url, content_type, false)

        update_module_graph(
          mod_url,
          id,
          id,
          code,
          source,
          content_type,
          config.tables || config.session
        )

        send_compiled(conn, code, result.sourcemap, content_type)

      {:error, errors} ->
        send_compile_error(conn, id, errors, config)
    end
  end

  defp serve_public(conn, path) do
    conn
    |> Conn.put_resp_content_type(Volt.Assets.mime_type(path))
    |> Conn.send_file(200, path)
    |> Conn.halt()
  end

  defp strip_prefix(path, prefix) do
    case String.replace_prefix(path, prefix <> "/", "") do
      ^path ->
        if path == prefix, do: {:ok, ""}, else: :no_match

      rest ->
        {:ok, rest}
    end
  end

  defp serve(conn, relative, config) do
    file_path = config.root |> Path.join(relative) |> Path.expand()

    cond do
      not Volt.Path.inside?(file_path, config.root) ->
        conn

      File.regular?(file_path) and explicit_asset_module_request?(conn) ->
        serve_asset_module(conn, file_path, relative, config)

      compilable?(file_path, config) and File.regular?(file_path) ->
        serve_compiled(conn, file_path, relative, config)

      Volt.Assets.asset?(file_path) and File.regular?(file_path) ->
        if asset_import_request?(conn) do
          serve_asset_module(conn, file_path, relative, config)
        else
          serve_asset(conn, file_path)
        end

      true ->
        conn
    end
  end

  defp compilable?(path, config),
    do: Path.extname(path) in Volt.JS.Extensions.compilable(config.plugins)

  defp file_mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} when is_integer(mtime) -> mtime
      _ -> 0
    end
  end

  defp serve_compiled(conn, file_path, relative, config) do
    module_id = module_id_for_request(file_path, conn.query_string)
    request_relative = relative_for_module(relative, module_id)
    mtime = file_mtime(file_path)
    css_import? = css_import_request?(conn, module_id)
    content_type = content_type_for(module_id, css_import?)
    cache_key = cache_key_for(module_id, css_import?)

    # A compiled module imports vendor modules by their version, which changes
    # when a package is installed or bundled again.
    case current_cached(cache_key, mtime, config) do
      %{code: code, sourcemap: sourcemap} ->
        send_compiled(conn, code, sourcemap, content_type)

      nil ->
        compile_and_serve(
          conn,
          module_id,
          request_relative,
          mtime,
          content_type,
          cache_key,
          css_import?,
          config
        )
    end
  end

  defp current_cached(cache_key, mtime, config) do
    case Volt.Cache.get(cache_key, mtime, config.tables || config.session) do
      %{vendor_hash: vendor_hash} = entry when is_binary(vendor_hash) ->
        if vendor_hash == vendor_hash(config), do: entry

      entry ->
        entry
    end
  end

  defp compile_and_serve(
         conn,
         module_id,
         relative,
         mtime,
         content_type,
         cache_key,
         css_import?,
         config
       ) do
    file_path = Volt.Plugin.EmbeddedModule.parent_path(module_id)
    source = File.read!(file_path)

    with {:ok, module_source, cacheable?} <- module_source(file_path, source, config),
         {:ok, result} <-
           Volt.Pipeline.compile(module_id, module_source, pipeline_opts(config, module_id)) do
      Volt.HMR.clear_error(file_path, session: config.session)
      Volt.HMR.GlobGraph.update_from_source(file_path, source, config.tables || config.session)

      Volt.HMR.ImportGraph.update_from_compiled(
        file_path,
        result.code,
        config.tables || config.session
      )

      Volt.HMR.StyleDependencies.update_from_compile(
        file_path,
        source,
        result,
        config.tables || config.session
      )

      result = rewrite_dev_css_urls(result, file_path, config)
      mod_url = Volt.URL.join(config.prefix, relative)

      code = code_for_request(result, mod_url, content_type, css_import?)

      code =
        if css_import?,
          do: code,
          else: maybe_add_component_style(code, result, module_id, source, mod_url, config)

      graph_url = if css_import?, do: URL.append_query(mod_url, "import"), else: mod_url

      update_module_graph(
        graph_url,
        graph_url,
        file_path,
        code,
        source,
        content_type,
        config.tables || config.session
      )

      entry = %Volt.DevServer.CacheEntry{
        code: code,
        sourcemap: result.sourcemap,
        css: result.css,
        hashes: result.hashes,
        content_type: content_type,
        vendor_hash: vendor_hash(config)
      }

      if cacheable?,
        do: Volt.Cache.put(cache_key, mtime, entry, config.tables || config.session)

      send_compiled(conn, code, result.sourcemap, content_type)
    else
      {:error, errors} ->
        send_compile_error(conn, file_path, errors, config)
    end
  end

  # CommonJS/UMD files are converted to ES modules, with the modules they
  # require bundled in. Those are not tracked for invalidation, so a module
  # that requires others is rebuilt on every request instead of cached.
  defp module_source(file_path, source, config) do
    if Volt.JS.CommonJS.commonjs?(source, file_path) do
      opts = [
        modules: Enum.reject([config.node_modules | config.resolve_dirs], &is_nil/1),
        module_types: config.module_types
      ]

      with {:ok, code} <- Volt.JS.CommonJS.to_esm(file_path, opts) do
        {:ok, code, not requires_modules?(source, file_path)}
      end
    else
      {:ok, source, true}
    end
  end

  defp requires_modules?(source, file_path) do
    not match?({:ok, []}, OXC.select(source, Path.basename(file_path), :require_calls))
  end

  defp pipeline_opts(config, importer) do
    [
      target: config.target,
      import_source: config.import_source,
      vapor: config.vapor,
      custom_renderer: config.custom_renderer,
      node_modules: config.node_modules,
      resolve_dirs: config.resolve_dirs,
      sourcemap: true,
      mode: :development,
      plugins: config.plugins,
      define: config.define,
      rewrite_import: &rewrite_dev_specifier(&1, importer, config)
    ]
  end

  defp update_module_graph(mod_url, cache_key, file_path, code, source, content_type, session) do
    imports =
      case OXC.select(code, Path.basename(file_path), :import_specifiers) do
        {:ok, imports} -> Enum.map(imports, &normalize_module_graph_import(&1, mod_url))
        {:error, _} -> []
      end

    Volt.HMR.ModuleGraph.update_module(mod_url, cache_key, file_path, imports,
      session: session,
      type: module_graph_type(content_type),
      self_accepting: Volt.HMR.Boundary.self_accepting?(source)
    )
  end

  defp normalize_module_graph_import("/" <> _ = specifier, _graph_url),
    do: strip_cache_query(specifier)

  defp normalize_module_graph_import("." <> _ = specifier, graph_url) do
    graph_url
    |> Path.dirname()
    |> Path.join(specifier)
    |> Path.expand("/")
    |> strip_cache_query()
  end

  defp normalize_module_graph_import(specifier, _graph_url), do: specifier

  defp strip_cache_query(specifier) do
    uri = URI.parse(specifier)

    query =
      (uri.query || "")
      |> Volt.URL.decode_query()
      |> Map.drop(["t", "v"])
      |> URI.encode_query()

    %{uri | query: if(query == "", do: nil, else: query)}
    |> URI.to_string()
  end

  defp module_graph_type(content_type) do
    if Volt.MIME.css?(content_type), do: :css, else: :js
  end

  defp send_compiled(conn, code, sourcemap, content_type) do
    body =
      if sourcemap do
        encoded = Base.encode64(sourcemap)
        code <> "\n//# sourceMappingURL=data:application/json;base64,#{encoded}\n"
      else
        code
      end

    conn
    |> Conn.put_resp_content_type(content_type)
    |> Conn.put_resp_header("cache-control", "no-cache, no-store, must-revalidate")
    |> Conn.send_resp(200, body)
    |> Conn.halt()
  end

  defp serve_asset(conn, file_path) do
    mime = Volt.Assets.mime_type(file_path)

    conn
    |> Conn.put_resp_content_type(mime)
    |> Conn.put_resp_header("cache-control", "no-cache, no-store, must-revalidate")
    |> Conn.send_file(200, file_path)
    |> Conn.halt()
  end

  defp serve_asset_module(conn, file_path, relative, config) do
    query = Volt.Assets.Query.decode(conn.query_string)
    url_path = Volt.URL.join(config.prefix, relative)
    prefix = Path.dirname(url_path)

    opts = [
      prefix: prefix,
      url_path: url_path,
      raw: Map.has_key?(query, "raw"),
      url: Map.has_key?(query, "url"),
      inline: Map.has_key?(query, "inline"),
      no_inline: Map.has_key?(query, "no-inline")
    ]

    case Volt.Assets.to_js_module(file_path, opts) do
      {:ok, code} ->
        conn
        |> Conn.put_resp_content_type(Volt.MIME.javascript())
        |> Conn.put_resp_header("cache-control", "no-cache, no-store, must-revalidate")
        |> Conn.send_resp(200, code)
        |> Conn.halt()

      {:error, reason} ->
        conn
        |> Conn.put_resp_content_type(Volt.MIME.javascript())
        |> Conn.send_resp(500, "// asset module error: #{inspect(reason)}")
        |> Conn.halt()
    end
  end

  defp module_id_for_request(file_path, ""), do: file_path
  defp module_id_for_request(file_path, query), do: Volt.URL.append_query(file_path, query)

  defp relative_for_module(relative, module_id) do
    case Volt.Plugin.EmbeddedModule.parse_id(module_id) do
      {:ok, _embedded} ->
        {_path, query} = URL.split_query(module_id)
        URL.append_query(relative, query)

      :error ->
        relative
    end
  end

  defp content_type_for(path, css_import?) do
    {base_path, _query} = URL.split_query(path)

    case {Path.extname(base_path), css_import?} do
      {".css", false} -> Volt.MIME.css()
      _ -> Volt.MIME.javascript()
    end
  end

  defp css_import_request?(conn, module_id) do
    {file_path, _query} = URL.split_query(module_id)

    embedded_style_request?(module_id) or
      (Path.extname(file_path) == ".css" and
         (Volt.CSS.Modules.css_module?(file_path) or import_query?(conn.query_string)))
  end

  defp embedded_style_request?(module_id) do
    match?(
      {:ok, %Volt.Plugin.EmbeddedModule.ID{type: :style}},
      Volt.Plugin.EmbeddedModule.parse_id(module_id)
    )
  end

  defp asset_import_request?(conn) do
    Volt.Assets.Query.module_request?(conn.query_string) or
      Enum.member?(Conn.get_req_header(conn, "sec-fetch-dest"), "script")
  end

  defp explicit_asset_module_request?(conn) do
    conn.query_string
    |> URL.decode_query()
    |> Map.keys()
    |> Enum.any?(&(&1 in ["raw", "url", "inline", "no-inline"]))
  end

  defp import_query?(query_string) do
    query_string
    |> URL.decode_query()
    |> Map.has_key?("import")
  end

  defp cache_key_for(file_path, true) do
    case URL.split_query(file_path) do
      {_path, ""} -> URL.append_query(file_path, "import")
      {_path, _query} -> file_path
    end
  end

  defp cache_key_for(file_path, false), do: file_path

  defp rewrite_dev_css_urls(%{type: :css, code: code} = result, file_path, config) do
    case Volt.CSS.AssetURLRewriter.rewrite_dev(code, file_path, config.root, config.prefix,
           grant_asset: &Volt.Dev.Assets.register(&1, config.tables || config.session)
         ) do
      {:ok, code} -> %{result | code: code}
      {:error, _} -> result
    end
  end

  defp rewrite_dev_css_urls(%{css: css} = result, file_path, config) when is_binary(css) do
    case Volt.CSS.AssetURLRewriter.rewrite_dev(css, file_path, config.root, config.prefix,
           grant_asset: &Volt.Dev.Assets.register(&1, config.tables || config.session)
         ) do
      {:ok, css} -> %{result | css: css}
      {:error, _} -> result
    end
  end

  defp rewrite_dev_css_urls(result, _file_path, _config), do: result

  defp code_for_request(result, mod_url, content_type, true) do
    result
    |> css_import_module(mod_url)
    |> maybe_inject_hmr_preamble(URL.append_query(mod_url, "import"), content_type)
    |> maybe_inject_dev_console_forwarder(content_type)
  end

  defp code_for_request(result, mod_url, content_type, false) do
    result.code
    |> maybe_inject_hmr_preamble(mod_url, content_type)
    |> maybe_inject_dev_console_forwarder(content_type)
  end

  # A component compiler such as Svelte's returns the component's CSS beside
  # its JavaScript, which the build puts in the stylesheet. In dev the module
  # adds it to the page itself, unless the plugin serves the file's styles as
  # embedded style modules, as Vue's does.
  defp maybe_add_component_style(code, %{css: css}, module_id, source, mod_url, config)
       when is_binary(css) do
    if module_id == Volt.Plugin.EmbeddedModule.parent_path(module_id) and
         not embedded_styles?(module_id, source, config) do
      IO.iodata_to_binary([
        support_module!("client/templates/component-style.ts", id: mod_url, css: css),
        "\n",
        code
      ])
    else
      code
    end
  end

  defp maybe_add_component_style(code, _result, _module_id, _source, _mod_url, _config),
    do: code

  defp embedded_styles?(path, source, config) do
    config.plugins
    |> Volt.PluginRunner.embedded_modules(path, source, mode: :development)
    |> Enum.any?(&(&1.type == :style))
  end

  defp css_import_module(%{code: code, css: nil}, mod_url) do
    css_update_module(mod_url, code, "")
  end

  defp css_import_module(%{code: code, css: css}, mod_url) do
    css_update_module(mod_url, css, code)
  end

  defp css_update_module(mod_url, css, exports) do
    [
      support_module!("client/templates/css-update.ts", id: mod_url, css: css),
      "\n",
      exports
    ]
    |> IO.iodata_to_binary()
  end

  # ── Import rewriting ──────────────────────────────────────────────

  defp rewrite_dev_specifier(specifier, importer, config) do
    {path_specifier, query} = Volt.JS.Specifier.split_query(specifier)

    case Volt.PluginRunner.resolve(config.plugins, path_specifier, importer) do
      {:ok, resolved} ->
        rewrite_plugin_resolved(path_specifier, resolved, query, config)

      :skip ->
        :keep

      nil ->
        rewrite_dev_specifier_by_type(path_specifier, query, importer, config)
    end
  end

  defp rewrite_dev_specifier_by_type(specifier, query, importer, config) do
    specifier = URL.append_query(specifier, query)

    cond do
      Volt.JS.Specifier.node_builtin?(specifier) ->
        :keep

      String.starts_with?(specifier, "#") ->
        rewrite_package_import(specifier, importer, config)

      Path.type(elem(URL.split_query(specifier), 0)) == :absolute ->
        rewrite_resolved_path(specifier, config)

      NPM.Resolution.PackageResolver.relative?(specifier) ->
        rewrite_relative(specifier, importer, config)

      true ->
        case Volt.JS.Resolver.resolve(specifier, config.aliases) do
          {:ok, resolved} -> rewrite_resolved_path(resolved, config)
          :pass -> rewrite_bare(specifier, config)
        end
    end
  end

  defp rewrite_plugin_resolved(specifier, resolved, query, config) do
    {resolved_path, resolved_query} = URL.split_query(resolved)
    query = join_queries(resolved_query, query)

    cond do
      # A package a plugin stands in for with a module of its own, such as one
      # that re-exports only the icons the application uses, is pre-bundled
      # from that module, as the build bundles it.
      Path.type(resolved_path) != :absolute and
          Vendor.package?(specifier, vendor_opts(config)) ->
        rewrite_bare(URL.append_query(specifier, query), config)

      Path.type(resolved_path) != :absolute ->
        {:rewrite, virtual_url(resolved_path, query)}

      Volt.Path.inside?(resolved_path, config.root) ->
        rewrite_root_path(resolved_path, query, config)

      # A package a plugin provides, such as Svelte's runtime, is served from
      # the pre-bundle, which resolves the import through the same plugin.
      NPM.Resolution.PackageResolver.bare?(specifier) ->
        rewrite_bare(URL.append_query(specifier, query), config)

      true ->
        :keep
    end
  end

  defp rewrite_package_import(specifier, importer, config) do
    case NPM.Resolution.PackageResolver.resolve(specifier, Path.dirname(importer),
           extensions: Volt.JS.Extensions.resolvable(config.plugins),
           conditions: Volt.JS.Resolution.browser_conditions()
         ) do
      {:ok, resolved} -> rewrite_resolved_path(resolved, config)
      _ -> :keep
    end
  end

  defp rewrite_relative(specifier, importer, config) do
    {path_specifier, query} = URL.split_query(specifier)
    resolved = Path.expand(Path.join(Path.dirname(importer), path_specifier))

    rewrite_root_path(resolved, query, config)
  end

  defp rewrite_resolved_path(resolved, config) do
    {resolved, query} = URL.split_query(resolved)
    rewrite_root_path(resolved, query, config)
  end

  defp rewrite_root_path(resolved, query, config) do
    if Volt.Path.inside?(resolved, config.root) do
      resolved = resolve_with_extension(resolved, config.plugins)
      relative = Path.relative_to(resolved, config.root)
      {:rewrite, dev_url_for(config.prefix, relative, resolved, query)}
    else
      :keep
    end
  end

  defp rewrite_bare(specifier, config) do
    specifier = Volt.PluginRunner.prebundle_alias(config.plugins, specifier)

    {:rewrite, Vendor.vendor_url(specifier, vendor_opts(config))}
  end

  defp dev_url_for(prefix, relative, resolved, query) do
    url = Volt.URL.join(prefix, relative)

    cond do
      query != "" -> URL.append_query(url, query)
      Path.extname(resolved) == ".css" -> URL.append_query(url, "import")
      Volt.Assets.asset?(resolved) -> URL.append_query(url, "import")
      true -> url
    end
  end

  defp virtual_url(id, query \\ "") do
    "/@volt/virtual/#{Vendor.encode_specifier(id)}"
    |> URL.append_query(query)
  end

  defp join_queries("", query), do: query
  defp join_queries(query, ""), do: query
  defp join_queries(left, right), do: left <> "&" <> right

  defp resolve_with_extension(path, plugins) do
    if Path.extname(path) != "" and File.regular?(path) do
      path
    else
      case NPM.Resolution.PackageResolver.try_resolve(path,
             extensions: Volt.JS.Extensions.resolvable(plugins)
           ) do
        {:ok, resolved} -> resolved
        :error -> path
      end
    end
  end

  # ── HMR preamble ──────────────────────────────────────────────────

  defp maybe_inject_hmr_preamble(code, mod_url, content_type) do
    if Volt.MIME.javascript?(content_type), do: hmr_preamble(mod_url) <> code, else: code
  end

  defp hmr_preamble(mod_url) do
    support_module!("client/templates/hmr-preamble.ts", mod_url: mod_url)
  end

  # ── Vendor pre-bundling ───────────────────────────────────────────

  defp prebundle_vendor(opts, true),
    do: Volt.Dev.Prebundled.ensure(opts, fn -> Vendor.prebundle(opts) end)

  defp prebundle_vendor(opts, false), do: Vendor.prebundle(opts)

  defp vendor_hash(config), do: Vendor.browser_hash(vendor_opts(config))

  defp serve_vendor(specifier, config, browser_hash) do
    vendor_opts = vendor_opts(config)

    if Vendor.current_browser_hash?(browser_hash, vendor_opts) do
      with {:ok, code} <- read_or_bundle_vendor(specifier, config, vendor_opts, browser_hash) do
        {:ok, version_vendor_imports(code, Vendor.browser_hash(vendor_opts))}
      end
    else
      {:error, :outdated}
    end
  end

  # Pre-bundles import their siblings and shared chunks relatively. Application
  # modules import the same files with the browser hash, and a browser treats
  # URLs that differ only in their query as separate module instances.
  defp version_vendor_imports(code, browser_hash) do
    case OXC.rewrite_specifiers(code, "vendor.js", fn specifier ->
           if NPM.Resolution.PackageResolver.relative?(specifier),
             do: {:rewrite, URL.append_query(specifier, "v=#{browser_hash}")},
             else: :keep
         end) do
      {:ok, rewritten} -> rewritten
      {:error, _} -> code
    end
  end

  defp read_or_bundle_vendor(specifier, config, vendor_opts, browser_hash) do
    with {:error, :not_found} <- Vendor.read(specifier, vendor_opts),
         {:error, :not_found} <- prebundle_on_demand(specifier, config, vendor_opts, browser_hash) do
      Vendor.bundle_on_demand(specifier, config.node_modules, vendor_opts)
    end
  end

  # An import the scan did not see joins the multi-entry pre-bundle, which is
  # bundled again, rather than being bundled alone with a runtime of its own.
  # The modules the page loaded so far import the previous pre-bundle, so the
  # page loads again, from the start.
  defp prebundle_on_demand(specifier, config, vendor_opts, browser_hash) do
    with :ok <- Vendor.include_on_demand(specifier, vendor_opts),
         prebundle_opts = Keyword.put(vendor_opts, :root, config.root),
         :ok <-
           Volt.Dev.Prebundled.refresh(prebundle_opts, fn ->
             Vendor.prebundle(prebundle_opts)
           end),
         {:ok, _code} = ok <- Vendor.read(specifier, vendor_opts) do
      if Vendor.current_browser_hash?(browser_hash, vendor_opts) do
        ok
      else
        Volt.HMR.broadcast(:update, %{path: specifier, changes: [:vendor]},
          session: config.session
        )

        {:error, :outdated}
      end
    else
      _not_bundled -> {:error, :not_found}
    end
  end

  defp vendor_opts(config) do
    [
      node_modules: config.node_modules,
      plugins: config.plugins,
      resolve_dirs: config.resolve_dirs,
      module_types: config.module_types
    ]
  end

  # ── Helpers ───────────────────────────────────────────────────────

  defp maybe_inject_dev_console_forwarder(code, content_type) do
    if Volt.MIME.javascript?(content_type), do: Volt.Dev.ConsoleForwarder.inject(code), else: code
  end

  # The HMR client shows the errors: a failed module fails its importers before
  # any script in this response could run.
  defp send_compile_error(conn, path, errors, config) do
    Volt.HMR.error(path, errors, session: config.session)
    message = "[Volt] Could not compile #{Path.relative_to(path, Paths.root())}"

    conn
    |> Conn.put_resp_content_type(Volt.MIME.javascript())
    |> Conn.send_resp(500, "throw new Error(#{Jason.encode!(message)})")
    |> Conn.halt()
  end

  defp client_module!(heartbeat_interval) do
    Volt.Priv.bundle!(@support_modules, "client/hmr.ts",
      format: :esm,
      define: %{"__VOLT_HEARTBEAT__" => Integer.to_string(heartbeat_interval)}
    )
  end

  defp support_module!(relative, bindings) do
    Volt.Priv.js!(@support_modules, relative, bindings, rewrite_specifiers: @runtime_rewrites)
  end
end
