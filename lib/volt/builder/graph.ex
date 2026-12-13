defmodule Volt.Builder.Graph do
  @moduledoc """
  A module graph collected and compiled in memory, from `Volt.Builder.compile_graph/2`.

  `files` are virtual files for `OXC.Bundle`: each compiled module under its
  label, with its imports rewritten to the labels of the modules they resolved
  to, and the package manifests that carry `sideEffects`. `entries` maps each
  entry path to its label, and `styles` the label of each module that compiles
  to CSS as well as JavaScript, such as a Svelte component, to that CSS.
  """

  @enforce_keys [:entries, :files]
  defstruct [:entries, :files, styles: %{}]

  @type t :: %__MODULE__{
          entries: %{Path.t() => String.t()},
          files: [{String.t(), String.t()}],
          styles: %{String.t() => String.t()}
        }
end
