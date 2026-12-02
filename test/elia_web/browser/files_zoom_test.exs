defmodule EliaWeb.Browser.FilesZoomTest do
  @moduledoc """
  The code view's own zoom in a real headless Chromium (BROWSER-8).

  EXPL-34 - EXPL-36 (specs/file-explorer.md) keep the size of the code in the
  browser: a control in the source view's header, a size the code pane alone
  follows, and the value in `localStorage`. `Phoenix.LiveViewTest`, which runs
  no JavaScript, sees the elements the server sends and none of what the
  buttons do to the pane, what a reload keeps or what an unreadable stored
  value becomes, so that is asked for here.

  A browser run needs built assets and the user-wide Playwright CLI (BROWSER-2,
  BROWSER-6), and is excluded from a plain `mix test` (BROWSER-5):

      mix assets.build
      ELIA_BROWSER_TESTS=1 mix test --only real_browser
  """

  use EliaWeb.BrowserCase

  alias Elia.Workspace

  @dir "browser_files_zoom_fixture"

  setup do
    dir = Path.join(Workspace.root(), @dir)
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "sample.ex"), "defmodule Sample do\n  def a, do: 1\nend\n")

    on_exit(fn -> File.rm_rf!(dir) end)
    :ok
  end

  # EXPL-34, EXPL-35, EXPL-36: a click sizes the code and nothing else, the
  # readout follows it, 8px is the end of the range, and a page loaded again
  # opens the code at the size the browser kept.
  test "the buttons size the code and nothing else", %{conn: conn} do
    conn = conn |> visit(files_url("#{@dir}/sample.ex")) |> mounted()

    assert value(conn, code_size()) == 13
    assert value(conn, readout()) == "13px"
    header = value(conn, header_size())

    conn = click(conn, "#file-zoom-out")

    assert value(conn, code_size()) == 12
    assert value(conn, readout()) == "12px"

    # EXPL-36: the browser's own store, and nothing sent to the server.
    assert value(conn, "localStorage.getItem('elia:file-font-size')") == "12"

    # EXPL-35: the file's path and size in the header are the app's own size,
    # not the code's.
    assert value(conn, header_size()) == header

    # EXPL-34: four more steps reach the bottom of the range, where the button
    # that would go further is disabled and the one that goes back is not.
    conn = Enum.reduce(1..4, conn, fn _, conn -> click(conn, "#file-zoom-out") end)

    assert value(conn, code_size()) == 8
    assert value(conn, readout()) == "8px"
    assert value(conn, "document.querySelector('#file-zoom-out').disabled") == true
    assert value(conn, "document.querySelector('#file-zoom-in').disabled") == false
    assert value(conn, "localStorage.getItem('elia:file-font-size')") == "8"

    # EXPL-36: a page loaded again shows the size the browser kept.
    conn = conn |> visit(files_url("#{@dir}/sample.ex")) |> mounted()

    assert value(conn, code_size()) == 8
    assert value(conn, readout()) == "8px"
  end

  # EXPL-34, EXPL-36: 24px is the other end of the range, and a stored size
  # that is missing, not a number or outside 8 to 24 is 13px.
  test "the top of the range, and a stored size that cannot be read", %{conn: conn} do
    conn =
      conn
      |> visit(files_url("#{@dir}/sample.ex"))
      |> store("23")
      |> visit(files_url("#{@dir}/sample.ex"))

    conn = mounted(conn)

    assert value(conn, code_size()) == 23
    assert value(conn, readout()) == "23px"

    conn = click(conn, "#file-zoom-in")

    assert value(conn, code_size()) == 24
    assert value(conn, "document.querySelector('#file-zoom-in').disabled") == true
    assert value(conn, "document.querySelector('#file-zoom-out').disabled") == false

    for stored <- ["nonsense", "40", "0", ""] do
      conn = conn |> store(stored) |> visit(files_url("#{@dir}/sample.ex")) |> mounted()

      assert value(conn, code_size()) == 13,
             "a stored size of #{inspect(stored)} was applied"

      assert value(conn, readout()) == "13px"
    end
  end

  # EXPL-35: raw mode shows the file itself rather than the viewer's text, so
  # there is no code pane and no zoom control.
  test "the raw view has no zoom", %{conn: conn} do
    conn = visit(conn, files_url("#{@dir}/sample.ex", "raw"))

    assert_has(conn, "#file-raw")
    assert value(conn, "!!document.querySelector('#file-zoom')") == false
    assert value(conn, "!!document.querySelector('#file-pane')") == false
  end

  # The file's source view, as the page's own links name it.
  defp files_url(path, mode \\ nil) do
    query = if mode, do: %{path: path, mode: mode}, else: %{path: path}
    "/files?" <> URI.encode_query(query)
  end

  # A URL that loads the page with the browser's store as it was left.
  defp store(conn, value),
    do: evaluate(conn, "localStorage.setItem('elia:file-font-size', #{inspect(value)})")

  # EXPL-34: the size the code pane is drawn at.
  defp code_size,
    do: "parseFloat(getComputedStyle(document.querySelector('#file-pane')).fontSize)"

  # EXPL-35: the size the rest of the page is drawn at — the file's path.
  defp header_size,
    do: "parseFloat(getComputedStyle(document.querySelector('#file-path')).fontSize)"

  defp readout, do: "document.querySelector('#file-zoom-value').textContent.trim()"

  # What an expression in the page comes to, for the assertions above.
  defp value(conn, expression) do
    test = self()
    evaluate(conn, expression, fn result -> send(test, {:value, result}) end)
    assert_receive {:value, result}
    result
  end

  # The zoom control is a hook, so the readout and the buttons are the page's
  # once it has mounted, and a click before that does nothing. The content
  # element's own hook (EXPL-13) mounts in the same pass and leaves a mark that
  # is visible from here, which is what this waits for.
  defp mounted(conn) do
    wait_until(
      conn,
      "!!document.querySelector('#file-content span[class^=\"hljs-\"]')",
      "the page's hooks never mounted (EXPL-34)"
    )
  end

  # A promise the page resolves: the expression is evaluated until it is truthy
  # or the deadline passes, so the test never races the socket or the hook.
  defp wait_until(conn, expression, message, timeout \\ 10_000) do
    evaluate(
      conn,
      """
      new Promise(resolve => {
        const until = Date.now() + #{timeout}
        const check = () => {
          try {
            if (#{expression}) return resolve(true)
          } catch (e) {}
          if (Date.now() > until) return resolve(false)
          setTimeout(check, 25)
        }
        check()
      })
      """,
      [timeout: timeout + 2_000],
      fn reached -> assert reached, "#{message} (within #{timeout}ms)" end
    )
  end
end
