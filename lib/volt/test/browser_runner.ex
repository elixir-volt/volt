defmodule Volt.Test.BrowserRunner do
  @moduledoc """
  Executes Volt JavaScript and TypeScript tests inside a real browser via Playwright.

  This runner is intentionally small and mirrors `Volt.Test.Runner`'s result
  contract so ExUnit integration can switch between QuickBEAM and browser
  execution without changing assertions or reporting.

  The browser belongs to the run (see `Volt.Test.Browser`); each call opens a
  context in it, loads the file's bundled module and closes the context again.
  """

  alias Volt.Test.Browser
  alias Volt.Test.Config

  @type result :: map()

  @spec collect_file(Path.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def collect_file(path, opts \\ []) do
    with {:ok, tests} <- call_browser_runtime(path, :collect, nil, opts) do
      tests = Enum.map(tests, &Volt.Test.Result.Metadata.from_map!/1)
      Volt.Test.Shared.add_source_lines(path, tests)
    end
  end

  @spec run_file(Path.t(), keyword()) :: {:ok, result()} | {:error, term()}
  def run_file(path, opts \\ []) do
    with {:ok, result} <- call_browser_runtime(path, :run, nil, opts) do
      {:ok, Volt.Test.Result.from_map!(result)}
    end
  end

  @spec run_test(Path.t(), integer(), keyword()) :: {:ok, result()} | {:error, term()}
  def run_test(path, test_id, opts \\ []) when is_integer(test_id) do
    with {:ok, result} <- call_browser_runtime(path, :run, test_id, opts) do
      {:ok, Volt.Test.Result.from_map!(result)}
    end
  end

  defp call_browser_runtime(path, mode, test_id, opts) do
    config = Keyword.fetch!(opts, :config)
    timeout = Keyword.get(opts, :timeout, config.timeout)

    with {:ok, _pid} <- Browser.Supervisor.start(config) do
      Browser.with_page(browser(config), timeout, fn page ->
        with {:ok, module_url} <-
               Browser.module(path, Volt.Test.Shared.bundle_opts(path, config, opts)) do
          evaluate(page, module_url, path, mode, test_id, timeout)
        end
      end)
    end
  end

  defp browser(%Config{browsers: [browser | _]}), do: browser
  defp browser(%Config{}), do: :chromium

  # The page the run opens carries the test runtime, so it already has
  # `__voltExecuteBrowserTest`. Playwright's `evaluate` waits as long as the
  # test's promise takes, so the run's timeout is applied here; the context
  # closes after a timeout, which ends the test in the browser.
  defp evaluate(page, test_url, file, mode, test_id, timeout) do
    arg = %{
      "testUrl" => test_url,
      "file" => file,
      "mode" => Atom.to_string(mode),
      "testId" => test_id
    }

    task =
      Task.async(fn ->
        page_evaluate(page, "payload => globalThis.__voltExecuteBrowserTest(payload)", arg)
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> {:error, :timeout}
    end
  end

  # The playwright_ex dependency is only present in test environments, so its
  # functions are called without compile-time references.
  defp page_evaluate(page, expression, arg) do
    apply(Playwright.Page, :evaluate, [page, expression, arg])
  end
end
