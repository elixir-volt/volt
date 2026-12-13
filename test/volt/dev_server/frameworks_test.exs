defmodule Volt.DevServer.FrameworksTest do
  use Volt.TestSupport.DevServerCase

  describe "Vue SFCs" do
    test "serves compiled Vue SFC" do
      conn = call_dev_server("/assets/App.vue")
      assert conn.status == 200
      assert conn.resp_body =~ "msg"
    end

    test "serves Vue style blocks through self-imported embedded CSS modules" do
      File.write!(Path.join(@fixture_dir, "src/App.vue"), """
      <template><div class="my-widget">{{ msg }}</div></template>
      <script setup>const msg = 'hi'</script>
      <style>.my-widget { color: rebeccapurple }</style>
      """)

      conn = call_dev_server("/assets/App.vue")
      assert conn.status == 200
      refute conn.resp_body =~ "__volt_updateStyle"

      assert [style_url] =
               Regex.run(~r{/assets/App\.vue\?[^"']*type=style[^"']*}, conn.resp_body)

      style_conn = call_dev_server(style_url)
      assert style_conn.status == 200
      assert style_conn.resp_body =~ ".my-widget"
      assert style_conn.resp_body =~ "#639"
      assert style_conn.resp_body =~ "__volt_updateStyle"
    end

    test "tracks Vue style asset dependencies" do
      logo_path = Path.join(@fixture_dir, "src/logo.svg")
      vue_path = Path.join(@fixture_dir, "src/App.vue")

      File.write!(logo_path, "<svg></svg>")

      File.write!(vue_path, """
      <template><div class="logo">{{ msg }}</div></template>
      <script setup>const msg = 'hi'</script>
      <style>.logo { background: url('./logo.svg') }</style>
      """)

      conn = call_dev_server("/assets/App.vue")

      assert conn.status == 200
      assert Volt.HMR.StyleGraph.dependents(logo_path) == [vue_path]
    end

    test "removes stale Vue style asset dependencies" do
      logo_path = Path.join(@fixture_dir, "src/logo.svg")
      vue_path = Path.join(@fixture_dir, "src/App.vue")

      File.write!(logo_path, "<svg></svg>")

      File.write!(vue_path, """
      <template><div class="logo">{{ msg }}</div></template>
      <script setup>const msg = 'hi'</script>
      <style>.logo { background: url('./logo.svg') }</style>
      """)

      File.touch!(vue_path, {{2026, 1, 1}, {0, 0, 0}})
      assert call_dev_server("/assets/App.vue").status == 200
      assert Volt.HMR.StyleGraph.dependents(logo_path) == [vue_path]

      File.write!(vue_path, """
      <template><div>{{ msg }}</div></template>
      <script setup>const msg = 'hi'</script>
      """)

      File.touch!(vue_path, {{2026, 1, 1}, {0, 0, 1}})
      assert call_dev_server("/assets/App.vue").status == 200
      assert Volt.HMR.StyleGraph.dependents(logo_path) == []
      assert Volt.HMR.StyleGraph.dependencies_of(vue_path) == []
    end

    test "serves Vue SFCs with JavaScript postprocess transforms applied" do
      File.mkdir_p!(Path.join(@fixture_dir, "src/pages"))
      File.write!(Path.join(@fixture_dir, "src/pages/home.ts"), "export const page = 'home'")

      File.write!(Path.join(@fixture_dir, "src/WithMeta.vue"), """
      <script setup lang="ts">
      const pages = import.meta.glob('./pages/*.ts', { eager: true })
      const mode = import.meta.env.MODE
      </script>
      <template><p>{{ mode }}</p></template>
      """)

      conn = call_dev_server("/assets/WithMeta.vue")
      assert conn.status == 200
      refute conn.resp_body =~ "import.meta.glob"
      assert conn.resp_body =~ "/assets/pages/home.ts"
      assert conn.resp_body =~ ~s("MODE": "development")
      assert conn.resp_body =~ "import.meta.env.MODE"
    end
  end

  describe "Svelte components" do
    test "tracks Svelte style asset dependencies" do
      logo_path = Path.join(@fixture_dir, "src/logo.svg")
      svelte_path = Path.join(@fixture_dir, "src/App.svelte")

      File.write!(logo_path, "<svg></svg>")

      File.write!(svelte_path, """
      <script>const msg = 'hi'</script>
      <div class="logo">{msg}</div>
      <style>.logo { background: url('./logo.svg') }</style>
      """)

      conn = call_dev_server("/assets/App.svelte")

      assert conn.status == 200
      assert Volt.HMR.StyleGraph.dependents(logo_path) == [svelte_path]
    end

    test "adds the component's CSS to the page, with asset URLs rewritten" do
      File.write!(Path.join(@fixture_dir, "src/logo.svg"), "<svg></svg>")

      File.write!(Path.join(@fixture_dir, "src/App.svelte"), """
      <p class="logo">hi</p>
      <style>.logo { color: rebeccapurple; background: url('./logo.svg') }</style>
      """)

      conn = call_dev_server("/assets/App.svelte")
      assert conn.status == 200
      assert conn.resp_body =~ ~s(__volt_updateStyle("/assets/App.svelte")
      assert conn.resp_body =~ ~r/\.logo\.svelte-\w+ \{/
      refute conn.resp_body =~ "./logo.svg"
    end

    test "serves the runtime imports of a component from the pre-bundle" do
      File.write!(Path.join(@fixture_dir, "src/App.svelte"), """
      <script>let count = $state(0)</script>
      <button onclick={() => count++}>{count}</button>
      """)

      conn = call_dev_server("/assets/App.svelte")
      assert conn.status == 200

      refute conn.resp_body =~ ~s('svelte/internal/client')
      refute conn.resp_body =~ ~s('svelte/internal/disclose-version')
      assert [runtime_url] = Regex.run(~r{/@vendor/svelte\.js\?v=\w+}, conn.resp_body)

      runtime = call_dev_server(runtime_url)
      assert runtime.status == 200
      assert runtime.resp_body =~ "mount"
    end

    test "serves a package that ships Svelte components" do
      package = Path.join(@fixture_dir, "node_modules/fake-svelte-ui")
      File.mkdir_p!(package)

      File.write!(
        Path.join(package, "package.json"),
        ~s({"name":"fake-svelte-ui","type":"module","exports":{".":"./index.js"}})
      )

      File.write!(
        Path.join(package, "index.js"),
        "export { default as Button } from './Button.svelte';\n"
      )

      File.write!(Path.join(package, "Button.svelte"), """
      <script>let { label } = $props()</script>
      <button>{label}</button>
      """)

      File.write!(Path.join(@fixture_dir, "src/App.svelte"), """
      <script>import { Button } from 'fake-svelte-ui'</script>
      <Button label="hi" />
      """)

      conn = call_dev_server("/assets/App.svelte")
      assert conn.status == 200
      assert [package_url] = Regex.run(~r{/@vendor/fake-svelte-ui\.js\?v=\w+}, conn.resp_body)

      package_module = call_dev_server(package_url)
      assert package_module.status == 200
      refute package_module.resp_body =~ "$props()"
      assert package_module.resp_body =~ "./chunks/"
    end
  end

  describe "one Svelte runtime" do
    defmodule IconsPlugin do
      @behaviour Volt.Plugin

      # Maps a package's barrel to a module that re-exports only what the app
      # uses, as an icon plugin does for a library of thousands of components.
      @impl true
      def name, do: "icons"

      @impl true
      def resolve("fake-icons", _importer), do: {:ok, "virtual:fake-icons"}
      def resolve(_specifier, _importer), do: nil

      @impl true
      def load("virtual:fake-icons"),
        do: {:ok, "export { default as Used } from 'fake-icons/Used.svelte';\n"}

      def load(_id), do: nil
    end

    defmodule WidgetsPlugin do
      @behaviour Volt.Plugin

      @impl true
      def name, do: "widgets"

      @impl true
      def resolve("virtual:widgets", _importer), do: {:ok, "virtual:widgets"}
      def resolve(_specifier, _importer), do: nil

      @impl true
      def load("virtual:widgets"), do: {:ok, "export { Button } from 'fake-svelte-ui';\n"}
      def load(_id), do: nil
    end

    defmodule RunesModulePlugin do
      @behaviour Volt.Plugin

      # Compiles `.svelte.ts` modules as Svelte's `compileModule` would: the
      # output imports the runtime, the source does not.
      @impl true
      def name, do: "runes-module"

      @impl true
      def compile(path, _source, _opts) do
        if String.ends_with?(path, ".svelte.ts") do
          {:ok,
           %Volt.Pipeline.Result{
             code: """
             import * as $ from 'svelte/internal/client';
             export const count = $.state(0);
             """
           }}
        end
      end
    end

    setup do
      node_modules = Path.join(@fixture_dir, "node_modules")
      File.rm_rf!(Path.join(Volt.Paths.root(), "_build/volt/vendor"))
      %{node_modules: node_modules}
    end

    test "with a plugin that resolves a package to a virtual module", %{
      node_modules: node_modules
    } do
      package = Path.join(node_modules, "fake-icons")
      File.mkdir_p!(package)
      File.write!(Path.join(package, "package.json"), ~s({"name":"fake-icons","type":"module"}))

      File.write!(
        Path.join(package, "index.js"),
        Enum.map_join(~w(Used Unused), &"export { default as #{&1} } from './#{&1}.svelte';\n")
      )

      for name <- ~w(Used Unused) do
        File.write!(Path.join(package, "#{name}.svelte"), "<i class=\"icon-#{name}\"></i>\n")
      end

      File.write!(Path.join(@fixture_dir, "src/main.js"), """
      import { mount } from 'svelte'
      import { Used } from 'fake-icons'
      mount(Used, { target: document.body })
      """)

      bodies = crawl("/assets/main.js", plugins: [IconsPlugin])

      assert Enum.any?(Map.keys(bodies), &String.starts_with?(&1, "/@vendor/fake-icons.js"))
      refute Enum.any?(Map.keys(bodies), &String.starts_with?(&1, "/@volt/virtual/"))
      assert Enum.any?(Map.values(bodies), &(&1 =~ "icon-Used"))
      refute Enum.any?(Map.values(bodies), &(&1 =~ "icon-Unused"))
      assert runtime_copies(bodies) == 1
    end

    test "with a package only a plugin-loaded module imports" do
      write_svelte_ui_package!()

      File.write!(Path.join(@fixture_dir, "src/main.js"), """
      import { mount } from 'svelte'
      import { Button } from 'virtual:widgets'
      mount(Button, { target: document.body, props: { label: 'hi' } })
      """)

      bodies = crawl("/assets/main.js", plugins: [WidgetsPlugin])

      assert Enum.any?(Map.values(bodies), &(&1 =~ "fake-button"))
      assert runtime_copies(bodies) == 1
    end

    test "with runes modules and no .svelte files" do
      File.write!(
        Path.join(@fixture_dir, "src/counter.svelte.ts"),
        "export const count = $state(0)\n"
      )

      File.write!(Path.join(@fixture_dir, "src/main.ts"), """
      import { mount } from 'svelte'
      import { count } from './counter.svelte.ts'
      console.log(mount, count)
      """)

      opts = [plugins: [RunesModulePlugin]]

      init =
        Volt.DevServer.init([root: Path.join(@fixture_dir, "src"), prefix: "/assets"] ++ opts)

      assert {:ok, _code} =
               Volt.JS.Vendor.read("svelte/internal/disclose-version",
                 node_modules: init.node_modules,
                 plugins: init.plugins,
                 resolve_dirs: init.resolve_dirs,
                 module_types: init.module_types
               )

      assert runtime_copies(crawl("/assets/main.ts", opts)) == 1
    end
  end

  defp write_svelte_ui_package! do
    package = Path.join(@fixture_dir, "node_modules/fake-svelte-ui")
    File.mkdir_p!(package)

    File.write!(
      Path.join(package, "package.json"),
      ~s({"name":"fake-svelte-ui","type":"module","exports":{".":"./index.js"}})
    )

    File.write!(
      Path.join(package, "index.js"),
      "export { default as Button } from './Button.svelte';\n"
    )

    File.write!(Path.join(package, "Button.svelte"), """
    <script>let { label } = $props()</script>
    <button class="fake-button">{label}</button>
    """)
  end

  # Walks the module graph a browser would load from `entry`, as the dev server
  # serves it. A 504 says the pre-bundle changed under the page, which the
  # client answers by loading the page again, so the walk starts over.
  defp crawl(entry, opts, attempts \\ 3) do
    case crawl_modules([entry], opts, %{}) do
      :outdated when attempts > 1 -> crawl(entry, opts, attempts - 1)
      :outdated -> flunk("the pre-bundle was still outdated after #{attempts} page loads")
      bodies -> bodies
    end
  end

  defp crawl_modules([], _opts, bodies), do: bodies

  defp crawl_modules([url | rest], opts, bodies) when is_map_key(bodies, url),
    do: crawl_modules(rest, opts, bodies)

  defp crawl_modules([url | rest], opts, bodies) do
    conn = call_dev_server(url, opts)

    case conn.status do
      200 ->
        crawl_modules(
          rest ++ served_imports(conn.resp_body, url),
          opts,
          Map.put(bodies, url, conn.resp_body)
        )

      504 ->
        :outdated

      status ->
        flunk("#{url} answered #{status}: #{String.slice(conn.resp_body, 0, 200)}")
    end
  end

  defp served_imports(code, url) do
    {:ok, specifiers} = OXC.select(code, "module.js", :import_specifiers)

    specifiers
    |> Enum.filter(&(String.starts_with?(&1, "/") or String.starts_with?(&1, ".")))
    |> Enum.map(fn specifier ->
      uri = URI.merge("http://localhost" <> url, specifier)
      if uri.query, do: uri.path <> "?" <> uri.query, else: uri.path
    end)
  end

  defp runtime_copies(bodies),
    do: Enum.count(bodies, fn {_url, body} -> body =~ "function create_effect(" end)
end
