defmodule Volt.Builder.BundleTest do
  use ExUnit.Case, async: false

  import Volt.Test.Sigils

  setup do
    tmp_dir =
      Path.expand(
        "volt-builder-bundle-#{System.unique_integer([:positive])}",
        System.tmp_dir!()
      )

    File.mkdir_p!(tmp_dir)

    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    %{tmp_dir: tmp_dir}
  end

  test "bundles relative TypeScript imports through the Builder graph", %{tmp_dir: tmp_dir} do
    write!(tmp_dir, "math.ts", ~TS"""
    export function add(left: number, right: number) {
      return left + right
    }
    """)

    entry =
      write!(tmp_dir, "math.test.ts", ~TS"""
      import { test, expect } from 'volt:test'
      import { add } from './math'

      test('adds', () => {
        expect(add(1, 2)).toBe(3)
      })
      """)

    assert {:ok,
            %Volt.Builder.Bundle{
              entry: ^entry,
              code: code,
              sourcemap: sourcemap,
              files: files
            }} =
             Volt.Builder.bundle(
               entry: entry,
               plugins: [Volt.Test.Plugin],
               minify: false,
               sourcemap: true
             )

    assert is_binary(code)
    assert is_binary(sourcemap)
    assert entry in files
    assert Path.join(tmp_dir, "math.ts") in files
    refute code =~ "import { add }"
    assert code =~ "add"
  end

  test "bundles bare imports through the Builder graph", %{tmp_dir: tmp_dir} do
    write!(tmp_dir, "node_modules/tiny-pkg/package.json", ~S({"type":"module","main":"index.js"}))
    write!(tmp_dir, "node_modules/tiny-pkg/index.js", "export const label = 'tiny'\n")

    entry =
      write!(tmp_dir, "bare.test.ts", ~TS"""
      import { test, expect } from 'volt:test'
      import { label } from 'tiny-pkg'

      test('uses package import', () => {
        expect(label).toBe('tiny')
      })
      """)

    assert {:ok, %Volt.Builder.Bundle{code: code, files: files}} =
             Volt.Builder.bundle(entry: entry, plugins: [Volt.Test.Plugin], minify: false)

    assert code =~ "tiny"
    assert Path.join(tmp_dir, "node_modules/tiny-pkg/index.js") in files
  end

  test "bundles Volt client virtual imports through the Builder graph", %{tmp_dir: tmp_dir} do
    entry =
      write!(tmp_dir, "client.test.ts", ~TS"""
      import { test, expect } from 'volt:test'
      import { renderErrorOverlay } from 'volt:client/overlay'
      import { preloadDep } from 'volt:client/preload'

      test('uses client internals', () => {
        expect(typeof renderErrorOverlay).toBe('function')
        expect(typeof preloadDep).toBe('function')
      })
      """)

    assert {:ok, %Volt.Builder.Bundle{code: code, files: files}} =
             Volt.Builder.bundle(entry: entry, plugins: [Volt.Test.Plugin], minify: false)

    assert code =~ "renderErrorOverlay"
    refute code =~ "volt:client/overlay"
    refute code =~ "volt:client/preload"
    assert Enum.any?(files, &String.ends_with?(&1, "priv/ts/client/overlay.ts"))
    assert Enum.any?(files, &String.ends_with?(&1, "priv/ts/client/preload.ts"))
  end

  test "returns module resolution errors", %{tmp_dir: tmp_dir} do
    entry = write!(tmp_dir, "missing.test.ts", "import './missing'\n")

    assert {:error, {:not_found, missing}} =
             Volt.Builder.bundle(entry: entry, plugins: [Volt.Test.Plugin])

    assert missing == Path.join(tmp_dir, "missing")
  end

  describe "compile_graph/2" do
    defmodule WidgetPlugin do
      @behaviour Volt.Plugin

      @impl true
      def name, do: "widget"

      @impl true
      def extensions(:compile), do: [".widget"]
      def extensions(_kind), do: []

      @impl true
      def compile(path, source, _opts) do
        if Path.extname(path) == ".widget" do
          {:ok,
           %Volt.Pipeline.Result{
             code: "export default #{Jason.encode!(String.trim(source))};",
             css: ".widget { color: red }"
           }}
        end
      end
    end

    setup %{tmp_dir: tmp_dir} do
      node_modules = Path.join(tmp_dir, "node_modules")

      write!(node_modules, "shared/package.json", ~s({"name":"shared","main":"index.js"}))
      write!(node_modules, "shared/index.js", "export const count = { value: 0 };\n")
      write!(node_modules, "widgets/package.json", ~s({"name":"widgets","main":"index.js"}))

      write!(node_modules, "widgets/index.js", """
      export { default as Hello } from './Hello.widget';
      export { count } from 'shared';
      """)

      write!(node_modules, "widgets/Hello.widget", "hello")

      %{node_modules: node_modules}
    end

    test "compiles package modules a plugin owns and collects shared modules once",
         %{tmp_dir: tmp_dir, node_modules: node_modules} do
      entries = [
        Path.join(node_modules, "widgets/index.js"),
        Path.join(node_modules, "shared/index.js")
      ]

      assert {:ok, %Volt.Builder.Graph{entries: labels, files: files}} =
               Volt.Builder.compile_graph(entries,
                 plugins: [WidgetPlugin],
                 node_modules: node_modules,
                 root: tmp_dir
               )

      assert labels == %{
               Path.join(node_modules, "widgets/index.js") => "widgets/index.js",
               Path.join(node_modules, "shared/index.js") => "shared/index.js"
             }

      files = Map.new(files)
      assert files["widgets/Hello.widget"] =~ ~s(export default "hello")
      assert Enum.count(files, fn {label, _code} -> label =~ "shared/" end) == 1

      assert {:ok, bundle} =
               OXC.Bundle.new(
                 entries: [{"widgets", "widgets/index.js"}, {"shared", "shared/index.js"}],
                 files: Map.to_list(files),
                 format: :esm
               )
               |> OXC.Bundle.run()

      widgets = Enum.find(bundle.outputs, &(&1.name == "widgets"))
      assert widgets.code =~ ~s(import { count } from "./shared.js")
      assert widgets.code =~ ~s("hello")
      refute widgets.code =~ "value: 0"
    end

    test "returns the CSS of compiled modules beside their JavaScript",
         %{tmp_dir: tmp_dir, node_modules: node_modules} do
      assert {:ok, %Volt.Builder.Graph{files: files, styles: styles}} =
               Volt.Builder.compile_graph([Path.join(node_modules, "widgets/index.js")],
                 plugins: [WidgetPlugin],
                 node_modules: node_modules,
                 root: tmp_dir
               )

      assert styles == %{"widgets/Hello.widget" => ".widget { color: red }"}
      refute files |> Map.new() |> Map.fetch!("widgets/Hello.widget") =~ "color: red"
    end
  end

  defp write!(root, path, contents) do
    path = Path.join(root, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    path
  end
end
