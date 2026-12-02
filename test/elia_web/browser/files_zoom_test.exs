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

    assert value(conn, sizes()) == %{"pane" => 13, "gutter" => 13, "content" => 13}
    assert value(conn, readout()) == "13px"

    header = value(conn, header_size())
    listing = value(conn, listing_size())

    conn = click(conn, "#file-zoom-out")

    # EXPL-35: the pane, its gutter and the text itself are the code's size...
    assert value(conn, sizes()) == %{"pane" => 12, "gutter" => 12, "content" => 12}
    assert value(conn, readout()) == "12px"

    # EXPL-36: the browser's own store, and nothing sent to the server.
    assert value(conn, "localStorage.getItem('elia:file-font-size')") == "12"

    # ...while the file's path and size in the header, and the listing beside
    # the pane, are the app's own size.
    assert value(conn, header_size()) == header
    assert value(conn, listing_size()) == listing

    # EXPL-34: four more steps reach the bottom of the range, where the button
    # that would go further is disabled and the one that goes back is not.
    conn = Enum.reduce(1..4, conn, fn _, conn -> click(conn, "#file-zoom-out") end)

    assert value(conn, content_size()) == 8
    assert value(conn, readout()) == "8px"
    assert value(conn, "document.querySelector('#file-zoom-out').disabled") == true
    assert value(conn, "document.querySelector('#file-zoom-in').disabled") == false
    assert value(conn, "localStorage.getItem('elia:file-font-size')") == "8"

    # EXPL-36: a page loaded again shows the size the browser kept, and what
    # applies it is the head's own inline script rather than the bundle.
    conn = conn |> visit(files_url("#{@dir}/sample.ex")) |> mounted()

    assert value(conn, content_size()) == 8
    assert value(conn, readout()) == "8px"
    assert value(conn, head_applies_it?())
  end

  # EXPL-34, EXPL-36: 24px is the other end of the range, and a stored size
  # that is missing, not a number or outside 8 to 24 is 13px.
  test "the top of the range, and a stored size that cannot be read", %{conn: conn} do
    conn =
      conn
      |> visit(files_url("#{@dir}/sample.ex"))
      |> store("23")
      |> visit(files_url("#{@dir}/sample.ex"))
      |> mounted()

    assert value(conn, content_size()) == 23
    assert value(conn, readout()) == "23px"

    conn = click(conn, "#file-zoom-in")

    assert value(conn, content_size()) == 24
    assert value(conn, "document.querySelector('#file-zoom-in').disabled") == true
    assert value(conn, "document.querySelector('#file-zoom-out').disabled") == false

    for stored <- ["nonsense", "40", "0", ""] do
      conn =
        conn
        |> store(stored)
        |> visit(files_url("#{@dir}/sample.ex"))
        |> mounted()

      assert value(conn, content_size()) == 13,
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

  # EXPL-35: the size of the code — the pane it sits in, its gutter and the
  # text — which the zoom control changes.
  defp sizes do
    """
    (() => {
      const size = (el) => parseFloat(getComputedStyle(document.querySelector(el)).fontSize)
      return {
        pane: size('#file-pane'),
        gutter: size('#file-gutter'),
        content: size('#file-content'),
      }
    })()
    """
  end

  defp content_size,
    do: "parseFloat(getComputedStyle(document.querySelector('#file-content')).fontSize)"

  # EXPL-35: what the zoom must leave alone — the file's path in the header,
  # and the listing beside the pane.
  defp header_size,
    do: "parseFloat(getComputedStyle(document.querySelector('#file-path')).fontSize)"

  defp listing_size,
    do: "parseFloat(getComputedStyle(document.querySelector('[data-entry]')).fontSize)"

  defp readout, do: "document.querySelector('#file-zoom-value').textContent.trim()"

  # EXPL-36: what applies the size is the head's own inline script, which runs
  # as the page is parsed, rather than the bundle the page defers, which runs
  # only once the page has been parsed and a hook of it later still. That is
  # what leaves no page drawn at one size and jumping to another.
  defp head_applies_it? do
    """
    (() => {
      const scripts = Array.from(document.head.querySelectorAll('script'))
      const size = scripts.find(s => !s.src && s.textContent.includes('elia:file-font-size'))
      const bundle = scripts.find(s => s.src && s.src.includes('/assets/js/app.js'))
      return !!size && !!bundle && bundle.defer
    })()
    """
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

  # What an expression in the page comes to, for the assertions above.
  defp value(conn, expression) do
    test = self()
    evaluate(conn, expression, fn result -> send(test, {:value, result}) end)
    assert_receive {:value, result}
    result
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
