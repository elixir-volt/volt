defmodule Volt.JS.VendorTest do
  use ExUnit.Case, async: false

  @fixture_dir Path.join(System.tmp_dir!(), "volt-vendor-test")
  @node_modules Path.join(@fixture_dir, "node_modules")
  @deps_dir Path.join(@fixture_dir, "deps")

  setup do
    File.mkdir_p!(Path.join(@fixture_dir, "src"))
    File.mkdir_p!(Path.join(@node_modules, "fake-lib"))

    File.write!(
      Path.join(@node_modules, "fake-lib/package.json"),
      :json.encode(%{"name" => "fake-lib", "main" => "index.js"})
    )

    File.write!(
      Path.join(@node_modules, "fake-lib/index.js"),
      "export const greet = (name) => `Hello, ${name}!`;"
    )

    File.write!(
      Path.join(@fixture_dir, "src/app.ts"),
      "import { greet } from 'fake-lib'\nconsole.log(greet('world'))"
    )

    File.rm_rf!("_build/volt/vendor")

    on_exit(fn -> File.rm_rf!(@fixture_dir) end)
    :ok
  end

  @tag :tmp_dir
  test "distinct package roots cannot overwrite each other's vendor output", %{tmp_dir: root} do
    contexts =
      for name <- ["first", "second"] do
        modules = Path.join([root, name, "node_modules"])
        package = Path.join(modules, "same-lib")
        File.mkdir_p!(package)
        File.write!(Path.join(package, "package.json"), ~s({"name":"same-lib","main":"index.js"}))
        File.write!(Path.join(package, "index.js"), "export const value = '#{name}'")
        assert {:ok, code} = Volt.JS.Vendor.bundle_on_demand("same-lib", modules)
        {modules, code}
      end

    [{first, first_code}, {second, second_code}] = contexts
    assert first_code =~ "first"
    assert second_code =~ "second"
    assert {:ok, ^first_code} = Volt.JS.Vendor.read("same-lib", node_modules: first)
    assert {:ok, ^second_code} = Volt.JS.Vendor.read("same-lib", node_modules: second)
  end

  describe "prebundle/1" do
    test "detects bare imports and bundles them" do
      {:ok, vendor_map} =
        Volt.JS.Vendor.prebundle(
          root: Path.join(@fixture_dir, "src"),
          node_modules: @node_modules
        )

      assert Map.has_key?(vendor_map, "fake-lib")
    end

    test "logs only when packages are bundled, not when the cache is fresh" do
      opts = [root: Path.join(@fixture_dir, "src"), node_modules: @node_modules]

      assert ExUnit.CaptureLog.capture_log(fn ->
               Volt.JS.Vendor.prebundle(Keyword.put(opts, :force, true))
             end) =~
               "Pre-bundled"

      refute ExUnit.CaptureLog.capture_log(fn -> Volt.JS.Vendor.prebundle(opts) end) =~
               "Pre-bundled"
    end

    @tag :tmp_dir
    test "writes the cache under the project root while the working directory is elsewhere",
         %{tmp_dir: elsewhere} do
      # Mix changes the VM's working directory while it compiles a dependency,
      # as Phoenix's code reloader does during a request.
      {:ok, vendor_map} =
        File.cd!(elsewhere, fn ->
          Volt.JS.Vendor.prebundle(
            root: Path.join(@fixture_dir, "src"),
            node_modules: @node_modules,
            force: true
          )
        end)

      assert File.ls!(elsewhere) == []

      for {_specifier, path} <- vendor_map do
        assert String.starts_with?(path, Volt.Paths.expand("_build"))
        assert File.regular?(path)
      end

      assert {:ok, _code} =
               File.cd!(elsewhere, fn ->
                 Volt.JS.Vendor.read("fake-lib", node_modules: @node_modules)
               end)
    end

    test "an import that resolves to no package does not bundle the others again" do
      File.write!(
        Path.join(@fixture_dir, "src/provided.ts"),
        "import { value } from 'fake-lib'\nimport host from 'provided-by-the-page'\nconsole.log(value, host)"
      )

      on_exit(fn -> File.rm(Path.join(@fixture_dir, "src/provided.ts")) end)
      opts = [root: Path.join(@fixture_dir, "src"), node_modules: @node_modules]

      {:ok, vendor_map} = Volt.JS.Vendor.prebundle(Keyword.put(opts, :force, true))
      assert Map.has_key?(vendor_map, "fake-lib")
      refute Map.has_key?(vendor_map, "provided-by-the-page")

      refute ExUnit.CaptureLog.capture_log(fn -> Volt.JS.Vendor.prebundle(opts) end) =~
               "Pre-bundled"
    end

    test "is not repeated on every request until the sources are said to have changed" do
      opts = [root: Path.join(@fixture_dir, "src"), node_modules: @node_modules]

      prebundle = fn ->
        Volt.Dev.Prebundled.ensure(opts, fn -> Volt.JS.Vendor.prebundle(opts) end)
      end

      Volt.Dev.Prebundled.forget()
      on_exit(&Volt.Dev.Prebundled.forget/0)

      :ok = prebundle.()
      [cached] = Path.wildcard("_build/volt/vendor/*/fake-lib.js")
      File.rm!(cached)

      # Asked again, as on every request: nothing is scanned or bundled.
      :ok = prebundle.()
      refute File.exists?(cached)

      Volt.Dev.Prebundled.forget()
      :ok = prebundle.()
      assert File.exists?(cached)
    end

    test "caches bundled files on disk" do
      Volt.JS.Vendor.prebundle(
        root: Path.join(@fixture_dir, "src"),
        node_modules: @node_modules
      )

      assert [_] = Path.wildcard("_build/volt/vendor/*/fake-lib.js")
    end

    test "does not scan into node_modules under the root" do
      # A real package referenced only from *inside* node_modules.
      File.mkdir_p!(Path.join(@node_modules, "nested-only"))

      File.write!(
        Path.join(@node_modules, "nested-only/package.json"),
        :json.encode(%{"name" => "nested-only", "main" => "index.js"})
      )

      File.write!(Path.join(@node_modules, "nested-only/index.js"), "export const x = 1;")

      File.write!(
        Path.join(@node_modules, "fake-lib/extra.js"),
        "import { x } from 'nested-only'\nexport { x }\n"
      )

      # Scan the whole fixture, which contains both src/ and node_modules/.
      {:ok, vendor_map} =
        Volt.JS.Vendor.prebundle(root: @fixture_dir, node_modules: @node_modules)

      # The app's own bare import is still detected...
      assert Map.has_key?(vendor_map, "fake-lib")
      # ...but an import that only appears *inside* node_modules is not, since the
      # scan must not crawl dependency trees (thousands of files in real apps).
      refute Map.has_key?(vendor_map, "nested-only")
    end

    test "optimizes multiple packages in one shared dependency graph" do
      File.mkdir_p!(Path.join(@node_modules, "editor-a"))
      File.mkdir_p!(Path.join(@node_modules, "editor-b"))
      File.mkdir_p!(Path.join(@node_modules, "singleton-state"))

      File.write!(
        Path.join(@node_modules, "editor-a/package.json"),
        ~s({"name":"editor-a","main":"index.js"})
      )

      File.write!(
        Path.join(@node_modules, "editor-b/package.json"),
        ~s({"name":"editor-b","main":"index.js"})
      )

      File.write!(
        Path.join(@node_modules, "singleton-state/package.json"),
        ~s({"name":"singleton-state","main":"index.js"})
      )

      File.write!(
        Path.join(@node_modules, "editor-a/index.js"),
        "import { state } from 'singleton-state'; export const a = state;"
      )

      File.write!(
        Path.join(@node_modules, "editor-b/index.js"),
        "import { state } from 'singleton-state'; export const b = state;"
      )

      File.write!(
        Path.join(@node_modules, "singleton-state/index.js"),
        "export const state = { singleton: true };"
      )

      File.write!(
        Path.join(@fixture_dir, "src/app.ts"),
        "import { a } from 'editor-a'; import { b } from 'editor-b'; console.log(a, b);"
      )

      {:ok, vendor_map} =
        Volt.JS.Vendor.prebundle(
          root: Path.join(@fixture_dir, "src"),
          node_modules: @node_modules
        )

      assert Map.has_key?(vendor_map, "editor-a")
      assert Map.has_key?(vendor_map, "editor-b")

      {:ok, editor_a} = Volt.JS.Vendor.read("editor-a", node_modules: @node_modules)
      {:ok, editor_b} = Volt.JS.Vendor.read("editor-b", node_modules: @node_modules)

      assert [chunk] =
               [editor_a, editor_b]
               |> Enum.flat_map(&Regex.scan(~r{\.\/chunks\/[^"']+\.js}, &1))
               |> List.flatten()
               |> Enum.uniq()

      chunk_specifier = chunk |> String.trim_leading("./") |> String.trim_trailing(".js")
      {:ok, shared_chunk} = Volt.JS.Vendor.read(chunk_specifier, node_modules: @node_modules)
      assert shared_chunk =~ "singleton"
    end

    test "skips relative imports" do
      File.write!(
        Path.join(@fixture_dir, "src/local.ts"),
        "import { foo } from './app'"
      )

      {:ok, vendor_map} =
        Volt.JS.Vendor.prebundle(
          root: Path.join(@fixture_dir, "src"),
          node_modules: @node_modules
        )

      refute Map.has_key?(vendor_map, "./app")
    end

    test "keeps previous cache files when a later optimization fails" do
      defmodule StableSyntheticVendor do
        @behaviour Volt.Plugin

        def name, do: "stable-synthetic"

        def prebundle_entry("unstable-lib"),
          do: {:source, "unstable-lib.js", "export const value = 'stable'"}

        def prebundle_entry(_specifier), do: nil
      end

      defmodule BrokenSyntheticVendor do
        @behaviour Volt.Plugin

        def name, do: "broken-synthetic"
        def prebundle_entry("unstable-lib"), do: {:source, "unstable-lib.js", "const = ;"}
        def prebundle_entry(_specifier), do: nil
      end

      {:ok, stable} =
        Volt.JS.Vendor.bundle_on_demand("unstable-lib", @node_modules,
          plugins: [StableSyntheticVendor]
        )

      assert {:error, _} =
               Volt.JS.Vendor.bundle_on_demand("unstable-lib", @node_modules,
                 plugins: [BrokenSyntheticVendor]
               )

      assert {:ok, ^stable} =
               Volt.JS.Vendor.read("unstable-lib",
                 node_modules: @node_modules,
                 plugins: [StableSyntheticVendor]
               )
    end

    test "rebuilds cached synthetic entries when plugin prebundle source changes" do
      defmodule SyntheticVendorOne do
        @behaviour Volt.Plugin

        def name, do: "synthetic-one"

        def prebundle_entry("synthetic-lib"),
          do: {:source, "synthetic-lib.js", "export const value = 'one'"}

        def prebundle_entry(_specifier), do: nil
      end

      defmodule SyntheticVendorTwo do
        @behaviour Volt.Plugin

        def name, do: "synthetic-two"

        def prebundle_entry("synthetic-lib"),
          do: {:source, "synthetic-lib.js", "export const value = 'two'"}

        def prebundle_entry(_specifier), do: nil
      end

      {:ok, one} =
        Volt.JS.Vendor.bundle_on_demand("synthetic-lib", @node_modules,
          plugins: [SyntheticVendorOne]
        )

      {:ok, two} =
        Volt.JS.Vendor.bundle_on_demand("synthetic-lib", @node_modules,
          plugins: [SyntheticVendorTwo]
        )

      assert one =~ "one"
      assert two =~ "two"
    end

    test "outputs valid ESM (export, no module.exports)" do
      Volt.JS.Vendor.prebundle(
        root: Path.join(@fixture_dir, "src"),
        node_modules: @node_modules
      )

      {:ok, code} = Volt.JS.Vendor.read("fake-lib", node_modules: @node_modules)
      assert code =~ "greet"
      refute code =~ "module.exports"
    end

    test "React proxy exposes newer public React exports" do
      setup_fake_react_packages()

      File.write!(
        Path.join(@fixture_dir, "src/app.ts"),
        "import { act } from 'react'; console.log(act);"
      )

      {:ok, vendor_map} =
        Volt.JS.Vendor.prebundle(
          root: Path.join(@fixture_dir, "src"),
          node_modules: @node_modules,
          plugins: [Volt.Plugin.React]
        )

      assert Map.has_key?(vendor_map, "react")

      {:ok, react_proxy} =
        Volt.JS.Vendor.read("react", node_modules: @node_modules, plugins: [Volt.Plugin.React])

      assert react_proxy =~ ~r/export \{[^}]*act/s
    end

    test "shares full react-dom imports used by third-party vendors" do
      setup_fake_react_packages()
      File.mkdir_p!(Path.join(@node_modules, "react-using-dom"))

      File.write!(
        Path.join(@node_modules, "react-using-dom/package.json"),
        ~s({"name":"react-using-dom","main":"index.js","type":"module"})
      )

      File.write!(
        Path.join(@node_modules, "react-using-dom/index.js"),
        "import { flushSync } from 'react-dom'; export const value = flushSync();"
      )

      File.write!(
        Path.join(@fixture_dir, "src/app.ts"),
        "import React from 'react'; import { createRoot } from 'react-dom/client'; import { value } from 'react-using-dom'; console.log(React, createRoot, value);"
      )

      {:ok, vendor_map} =
        Volt.JS.Vendor.prebundle(
          root: Path.join(@fixture_dir, "src"),
          node_modules: @node_modules,
          plugins: [Volt.Plugin.React]
        )

      assert Map.has_key?(vendor_map, "react")
      assert Map.has_key?(vendor_map, "react-using-dom")

      {:ok, react_proxy} =
        Volt.JS.Vendor.read("react", node_modules: @node_modules, plugins: [Volt.Plugin.React])

      {:ok, react_using_dom} =
        Volt.JS.Vendor.read("react-using-dom",
          node_modules: @node_modules,
          plugins: [Volt.Plugin.React]
        )

      assert [shared_chunk] =
               [react_proxy, react_using_dom]
               |> Enum.flat_map(&Regex.scan(~r{\.\/chunks\/[^"']+\.js}, &1))
               |> List.flatten()
               |> Enum.uniq()

      chunk_specifier = shared_chunk |> String.trim_leading("./") |> String.trim_trailing(".js")

      {:ok, shared_code} =
        Volt.JS.Vendor.read(chunk_specifier,
          node_modules: @node_modules,
          plugins: [Volt.Plugin.React]
        )

      assert react_using_dom =~ "flushSync"
      assert shared_code =~ "domSingleton"
      refute react_proxy =~ "domSingleton ="
      refute react_using_dom =~ "domSingleton ="
    end

    test "React DOM proxy exposes full react-dom package exports" do
      setup_fake_react_packages()

      File.write!(
        Path.join(@fixture_dir, "src/app.ts"),
        "import { flushSync } from 'react-dom'; console.log(flushSync);"
      )

      {:ok, vendor_map} =
        Volt.JS.Vendor.prebundle(
          root: Path.join(@fixture_dir, "src"),
          node_modules: @node_modules,
          plugins: [Volt.Plugin.React]
        )

      assert Map.has_key?(vendor_map, "react-dom")

      {:ok, react_dom_proxy} =
        Volt.JS.Vendor.read("react-dom",
          node_modules: @node_modules,
          plugins: [Volt.Plugin.React]
        )

      assert react_dom_proxy =~ ~r/export \{[^}]*flushSync/s
    end
  end

  describe "CJS package bundling" do
    setup do
      File.mkdir_p!(Path.join(@node_modules, "cjs-lib"))

      File.write!(
        Path.join(@node_modules, "cjs-lib/package.json"),
        :json.encode(%{"name" => "cjs-lib", "main" => "index.js"})
      )

      File.write!(
        Path.join(@node_modules, "cjs-lib/index.js"),
        """
        'use strict';
        var helper = require('./helper');
        exports.value = helper.compute(42);
        exports.name = 'cjs-lib';
        """
      )

      File.write!(
        Path.join(@node_modules, "cjs-lib/helper.js"),
        """
        'use strict';
        exports.compute = function(x) { return x * 2; };
        """
      )

      File.write!(
        Path.join(@fixture_dir, "src/use-cjs.ts"),
        "import { value } from 'cjs-lib'\nconsole.log(value)"
      )

      :ok
    end

    test "converts CJS require/exports to valid ESM" do
      {:ok, vendor_map} =
        Volt.JS.Vendor.prebundle(
          root: Path.join(@fixture_dir, "src"),
          node_modules: @node_modules
        )

      assert Map.has_key?(vendor_map, "cjs-lib")

      {:ok, code} = Volt.JS.Vendor.read("cjs-lib", node_modules: @node_modules)
      assert code =~ "export"
      refute String.starts_with?(code, "\"use strict\";(function()")
    end

    test "resolves conditional CJS branches via process.env.NODE_ENV" do
      File.mkdir_p!(Path.join(@node_modules, "conditional-lib/cjs"))

      File.write!(
        Path.join(@node_modules, "conditional-lib/package.json"),
        :json.encode(%{"name" => "conditional-lib", "main" => "index.js"})
      )

      File.write!(
        Path.join(@node_modules, "conditional-lib/index.js"),
        """
        'use strict';
        if (process.env.NODE_ENV === 'production') {
          module.exports = require('./cjs/prod.js');
        } else {
          module.exports = require('./cjs/dev.js');
        }
        """
      )

      File.write!(
        Path.join(@node_modules, "conditional-lib/cjs/prod.js"),
        "'use strict';\nexports.mode = 'production';\n"
      )

      File.write!(
        Path.join(@node_modules, "conditional-lib/cjs/dev.js"),
        "'use strict';\nexports.mode = 'development';\n"
      )

      File.write!(
        Path.join(@fixture_dir, "src/use-conditional.ts"),
        "import { mode } from 'conditional-lib'\nconsole.log(mode)"
      )

      {:ok, _} =
        Volt.JS.Vendor.prebundle(
          root: Path.join(@fixture_dir, "src"),
          node_modules: @node_modules
        )

      {:ok, code} = Volt.JS.Vendor.read("conditional-lib", node_modules: @node_modules)
      assert code =~ "development"
    end

    test "bundles cross-package CommonJS dependencies through OXC" do
      File.mkdir_p!(Path.join(@node_modules, "dep-a"))
      File.mkdir_p!(Path.join(@node_modules, "dep-b"))

      File.write!(
        Path.join(@node_modules, "dep-a/package.json"),
        :json.encode(%{"name" => "dep-a", "main" => "index.js"})
      )

      File.write!(
        Path.join(@node_modules, "dep-a/index.js"),
        "'use strict';\nexports.a = 1;\n"
      )

      File.write!(
        Path.join(@node_modules, "dep-b/package.json"),
        :json.encode(%{"name" => "dep-b", "main" => "index.js"})
      )

      File.write!(
        Path.join(@node_modules, "dep-b/index.js"),
        """
        'use strict';
        var a = require('dep-a');
        exports.b = a.a + 1;
        """
      )

      File.write!(
        Path.join(@fixture_dir, "src/use-cross-dep.ts"),
        "import { b } from 'dep-b'\nconsole.log(b)"
      )

      {:ok, _} =
        Volt.JS.Vendor.prebundle(
          root: Path.join(@fixture_dir, "src"),
          node_modules: @node_modules
        )

      {:ok, code} = Volt.JS.Vendor.read("dep-b", node_modules: @node_modules)
      assert code =~ "require_dep_a"
      assert code =~ "exports.b = require_dep_a().a + 1"
    end
  end

  describe "resolve_dirs" do
    setup do
      File.mkdir_p!(Path.join(@deps_dir, "hex-lib"))

      File.write!(
        Path.join(@deps_dir, "hex-lib/package.json"),
        :json.encode(%{"name" => "hex-lib", "main" => "index.js"})
      )

      File.write!(
        Path.join(@deps_dir, "hex-lib/index.js"),
        "export const value = 'from deps';"
      )

      :ok
    end

    test "prebundles packages from additional resolve directories" do
      File.write!(
        Path.join(@fixture_dir, "src/app.ts"),
        "import { value } from 'hex-lib'\nconsole.log(value)"
      )

      {:ok, vendor_map} =
        Volt.JS.Vendor.prebundle(
          root: Path.join(@fixture_dir, "src"),
          node_modules: nil,
          resolve_dirs: [@deps_dir]
        )

      assert Map.has_key?(vendor_map, "hex-lib")

      {:ok, code} =
        Volt.JS.Vendor.read("hex-lib", node_modules: @node_modules, resolve_dirs: [@deps_dir])

      assert code =~ "from deps"
    end

    test "bundles on demand from additional resolve directories" do
      {:ok, code} =
        Volt.JS.Vendor.bundle_on_demand("hex-lib", nil, resolve_dirs: [@deps_dir])

      assert code =~ "from deps"
    end

    test "bundles Phoenix colocated JS from additional resolve directories" do
      File.mkdir_p!(Path.join(@deps_dir, "phoenix-colocated/my_app/MyAppWeb.DemoLive"))

      File.write!(
        Path.join(@deps_dir, "phoenix-colocated/my_app/index.js"),
        """
        import hook from './MyAppWeb.DemoLive/line_42.js'
        export const hooks = {'MyAppWeb.DemoLive.Sortable': hook}
        export default {hooks}
        """
      )

      File.write!(
        Path.join(@deps_dir, "phoenix-colocated/my_app/MyAppWeb.DemoLive/line_42.js"),
        "export default {mounted() { console.log('colocated hook mounted') }};"
      )

      File.write!(
        Path.join(@fixture_dir, "src/app.ts"),
        "import { hooks } from 'phoenix-colocated/my_app'\nconsole.log(hooks)"
      )

      {:ok, vendor_map} =
        Volt.JS.Vendor.prebundle(
          root: Path.join(@fixture_dir, "src"),
          node_modules: nil,
          resolve_dirs: [@deps_dir]
        )

      assert Map.has_key?(vendor_map, "phoenix-colocated/my_app")

      {:ok, code} =
        Volt.JS.Vendor.read("phoenix-colocated/my_app",
          node_modules: @node_modules,
          resolve_dirs: [@deps_dir]
        )

      assert code =~ "MyAppWeb.DemoLive.Sortable"
      assert code =~ "colocated hook mounted"
    end
  end

  describe "bundle_on_demand/2" do
    test "bundles a specifier not caught by prebundle" do
      {:ok, code} = Volt.JS.Vendor.bundle_on_demand("fake-lib", @node_modules)
      assert code =~ "greet"
    end

    test "caches the result for subsequent read/1 calls" do
      {:ok, _} = Volt.JS.Vendor.bundle_on_demand("fake-lib", @node_modules)
      {:ok, code} = Volt.JS.Vendor.read("fake-lib", node_modules: @node_modules)
      assert code =~ "greet"
    end

    test "returns error for unknown specifier" do
      assert {:error, _} = Volt.JS.Vendor.bundle_on_demand("nonexistent", @node_modules)
    end

    test "outputs ESM for CJS packages" do
      File.mkdir_p!(Path.join(@node_modules, "on-demand-cjs"))

      File.write!(
        Path.join(@node_modules, "on-demand-cjs/package.json"),
        :json.encode(%{"name" => "on-demand-cjs", "main" => "index.js"})
      )

      File.write!(
        Path.join(@node_modules, "on-demand-cjs/index.js"),
        "'use strict';\nexports.hello = 'world';\n"
      )

      {:ok, code} = Volt.JS.Vendor.bundle_on_demand("on-demand-cjs", @node_modules)
      assert code =~ "export"
      assert code =~ "hello"
    end
  end

  describe "read/1" do
    test "reads pre-bundled vendor file" do
      Volt.JS.Vendor.prebundle(
        root: Path.join(@fixture_dir, "src"),
        node_modules: @node_modules
      )

      {:ok, code} = Volt.JS.Vendor.read("fake-lib", node_modules: @node_modules)
      assert code =~ "greet"
    end

    test "returns error for missing vendor" do
      assert {:error, :not_found} =
               Volt.JS.Vendor.read("nonexistent", node_modules: @node_modules)
    end
  end

  defp setup_fake_react_packages do
    File.mkdir_p!(Path.join(@node_modules, "react"))
    File.mkdir_p!(Path.join(@node_modules, "react-dom"))

    File.write!(
      Path.join(@node_modules, "react/package.json"),
      ~s({"name":"react","main":"index.js","type":"module","exports":{".":"./index.js","./jsx-runtime":"./jsx-runtime.js","./jsx-dev-runtime":"./jsx-dev-runtime.js"}})
    )

    File.write!(
      Path.join(@node_modules, "react/index.js"),
      "export default { version: '19.0.0', act() {}, useState(value) { return [value, () => {}]; } }; export const version = '19.0.0'; export function act() {}; export function useState(value) { return [value, () => {}]; }"
    )

    File.write!(
      Path.join(@node_modules, "react/jsx-runtime.js"),
      "export function jsx() {}; export function jsxs() {};"
    )

    File.write!(
      Path.join(@node_modules, "react/jsx-dev-runtime.js"),
      "export function jsxDEV() {};"
    )

    File.write!(
      Path.join(@node_modules, "react-dom/package.json"),
      ~s({"name":"react-dom","type":"module","exports":{".":"./index.js","./client":"./client.js"}})
    )

    File.write!(
      Path.join(@node_modules, "react-dom/shared.js"),
      "export const domSingleton = { id: Math.random() };"
    )

    File.write!(
      Path.join(@node_modules, "react-dom/index.js"),
      "import { domSingleton } from './shared.js'; export function flushSync() { return domSingleton; }; export function createPortal() { return domSingleton; }; export const version = '19.0.0';"
    )

    File.write!(
      Path.join(@node_modules, "react-dom/client.js"),
      "import { domSingleton } from './shared.js'; export function createRoot() { return domSingleton; }; export function hydrateRoot() { return domSingleton; }; export const version = '19.0.0';"
    )
  end

  test "leaves on-demand bundling alone for a pre-bundle bundled from the packages on disk" do
    assert {:ok, _vendor_map} =
             Volt.JS.Vendor.prebundle(
               root: Path.join(@fixture_dir, "src"),
               node_modules: @node_modules
             )

    assert :skip = Volt.JS.Vendor.include_on_demand("fake-lib", node_modules: @node_modules)
  end

  describe "packages that ship Svelte components" do
    setup do
      package = Path.join(@node_modules, "fake-svelte-ui")
      File.mkdir_p!(package)

      File.write!(
        Path.join(package, "package.json"),
        :json.encode(%{
          "name" => "fake-svelte-ui",
          "type" => "module",
          "exports" => %{"." => %{"svelte" => "./index.js", "default" => "./index.js"}}
        })
      )

      File.write!(
        Path.join(package, "index.js"),
        "export { default as Button } from './Button.svelte';\n"
      )

      File.write!(Path.join(package, "Button.svelte"), """
      <script>
        import { onMount } from 'svelte'
        let { label } = $props()
        onMount(() => {})
      </script>
      <button class="fake-button">{label}</button>
      <style>.fake-button { color: rebeccapurple }</style>
      """)

      File.write!(Path.join(@fixture_dir, "src/app.ts"), """
      import { mount } from 'svelte'
      import { Button } from 'fake-svelte-ui'
      mount(Button, { target: document.body, props: { label: 'hi' } })
      """)

      :ok
    end

    test "compiles the components and shares one Svelte runtime with the app" do
      assert {:ok, vendor_map} =
               Volt.JS.Vendor.prebundle(
                 root: Path.join(@fixture_dir, "src"),
                 node_modules: @node_modules
               )

      ui = File.read!(vendor_map["fake-svelte-ui"])
      svelte = File.read!(vendor_map["svelte"])

      refute ui =~ "<script>"
      assert ui =~ "fake-button"
      assert ui =~ ~s["data-volt-id", "fake-svelte-ui/Button.svelte"]
      assert ui =~ "rebeccapurple"

      # Both import the runtime from one shared chunk instead of each carrying it.
      [runtime_chunk] = Regex.run(~r{\./chunks/[\w-]+\.js}, svelte)
      assert ui =~ runtime_chunk
      assert byte_size(ui) < 10_000
    end

    test "compiles components of a package found through resolve_dirs" do
      package = Path.join(@deps_dir, "fake_hex_svelte")
      File.mkdir_p!(Path.join(package, "assets"))

      File.write!(
        Path.join(package, "package.json"),
        :json.encode(%{
          "name" => "fake_hex_svelte",
          "type" => "module",
          "main" => "assets/index.js"
        })
      )

      File.write!(
        Path.join(package, "assets/index.js"),
        "export { default as Root } from './Root.svelte';\n"
      )

      File.write!(Path.join(package, "assets/Root.svelte"), "<p class=\"fake-root\">root</p>\n")

      File.write!(Path.join(@fixture_dir, "src/app.ts"), """
      import { mount } from 'svelte'
      import { Root } from 'fake_hex_svelte'
      mount(Root, { target: document.body })
      """)

      assert {:ok, vendor_map} =
               Volt.JS.Vendor.prebundle(
                 root: Path.join(@fixture_dir, "src"),
                 node_modules: @node_modules,
                 resolve_dirs: [@deps_dir]
               )

      root = File.read!(vendor_map["fake_hex_svelte"])
      assert root =~ "fake-root"
      assert root =~ "function Root"
      [runtime_chunk] = Regex.run(~r{\./chunks/[\w-]+\.js}, File.read!(vendor_map["svelte"]))
      assert root =~ runtime_chunk
    end

    test "adds a specifier requested on demand to later pre-bundles" do
      File.write!(Path.join(@fixture_dir, "src/app.ts"), "import { mount } from 'svelte'\n")
      opts = [root: Path.join(@fixture_dir, "src"), node_modules: @node_modules]

      assert {:ok, vendor_map} = Volt.JS.Vendor.prebundle(opts)
      refute Map.has_key?(vendor_map, "fake-svelte-ui")

      assert :ok = Volt.JS.Vendor.include_on_demand("fake-svelte-ui", node_modules: @node_modules)
      assert {:ok, vendor_map} = Volt.JS.Vendor.prebundle(opts)

      [runtime_chunk] = Regex.run(~r{\./chunks/[\w-]+\.js}, File.read!(vendor_map["svelte"]))
      assert File.read!(vendor_map["fake-svelte-ui"]) =~ runtime_chunk
    end

    test "bundles a component of the package on demand in the same way" do
      opts = [plugins: [], node_modules: @node_modules]

      assert {:ok, _vendor_map} =
               Volt.JS.Vendor.prebundle(
                 root: Path.join(@fixture_dir, "src"),
                 node_modules: @node_modules
               )

      assert {:ok, code} =
               Volt.JS.Vendor.bundle_on_demand(
                 "fake-svelte-ui/Button.svelte",
                 @node_modules,
                 opts
               )

      refute code =~ "<script>"
      assert code =~ "fake-button"
    end

    test "pre-bundles the runtime imports the Svelte compiler adds to app components" do
      File.rm!(Path.join(@fixture_dir, "src/app.ts"))
      File.write!(Path.join(@fixture_dir, "src/App.svelte"), "<p>hi</p>\n")

      assert {:ok, vendor_map} =
               Volt.JS.Vendor.prebundle(
                 root: Path.join(@fixture_dir, "src"),
                 node_modules: @node_modules
               )

      assert Map.has_key?(vendor_map, "svelte")
      assert Map.has_key?(vendor_map, "svelte/internal/disclose-version")
      assert Map.has_key?(vendor_map, "svelte/internal/flags/legacy")

      # A flag module changes the runtime the entries share, rather than a copy of its own.
      legacy = File.read!(vendor_map["svelte/internal/flags/legacy"])
      assert legacy =~ "./chunks/"
    end
  end

  describe "vendor_url/1" do
    test "adds a stable browser hash when options are provided" do
      url = Volt.JS.Vendor.vendor_url("vue", node_modules: @node_modules, plugins: [])

      assert url =~ "/@vendor/vue.js?v="
      assert Volt.JS.Vendor.vendor_url("vue", node_modules: @node_modules, plugins: []) == url

      refute Volt.JS.Vendor.vendor_url("vue",
               node_modules: @node_modules,
               plugins: [Volt.Plugin.React]
             ) == url
    end

    # A lockfile is known by its size and modification time, as a package
    # manager's write changes both.
    test "browser hash changes when a lockfile changes" do
      lockfile = Path.join(@fixture_dir, "npm.lock")
      File.write!(lockfile, ~s({"lockfileVersion":1,"packages":{}}))
      first = Volt.JS.Vendor.browser_hash(node_modules: @node_modules, plugins: [])

      File.write!(lockfile, ~s({"lockfileVersion":1,"packages":{"vue":{}}}))
      File.touch!(lockfile, System.os_time(:second) + 2)
      second = Volt.JS.Vendor.browser_hash(node_modules: @node_modules, plugins: [])

      refute first == second
    end

    test "generates URL path for specifier" do
      assert Volt.JS.Vendor.vendor_url("vue") == "/@vendor/vue.js"
    end

    test "handles scoped packages" do
      url = Volt.JS.Vendor.vendor_url("@vue/reactivity")
      assert url =~ "/@vendor/"
      assert url =~ ".js"

      decoded =
        url
        |> String.trim_leading("/@vendor/")
        |> String.trim_trailing(".js")
        |> Volt.JS.Vendor.decode_specifier()

      assert decoded == "@vue/reactivity"
    end
  end
end
