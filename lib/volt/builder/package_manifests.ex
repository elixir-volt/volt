defmodule Volt.Builder.PackageManifests do
  @moduledoc """
  Carries the `sideEffects` field of bundled packages into the bundle input.

  Modules are bundled from a virtual project in which a package's files sit
  under the package name (see `Volt.Builder.Naming.module_label/2`), without
  the package's `package.json`. Rolldown reads `sideEffects` from the nearest
  `package.json`, so without one it keeps every module that runs code at the
  top level, such as each icon of an icon library wrapped in `forwardRef`. A
  minimal manifest at the package root restores what the package declared.
  """

  alias NPM.Resolution.PackageResolver

  @doc """
  Returns a `{label, json}` virtual file for each package of `modules` whose
  `package.json` declares `sideEffects`.
  """
  @spec files([{String.t(), String.t(), term()}]) :: [{String.t(), String.t()}]
  def files(modules) do
    modules
    |> Enum.flat_map(&package/1)
    |> Enum.uniq()
    |> Enum.flat_map(&manifest_file/1)
  end

  # A package module's label is its path below `node_modules`, so the label
  # starts with the package's directory in the virtual project.
  defp package({module_id, label, _source}) do
    {path, _query} = Volt.URL.split_query(module_id)

    case String.split(path, "/node_modules/") do
      [_outside_node_modules] ->
        []

      parts ->
        {name, _subpath} = PackageResolver.split_specifier(label)
        node_modules = parts |> Enum.drop(-1) |> Enum.join("/node_modules/")
        [{name, Path.join([node_modules, "node_modules", name])}]
    end
  end

  defp manifest_file({label_dir, dir}) do
    case PackageResolver.nearest_package(dir) do
      {:ok, ^dir, %{"sideEffects" => side_effects}} ->
        [{label_dir <> "/package.json", Jason.encode!(%{"sideEffects" => side_effects})}]

      _ ->
        []
    end
  end
end
