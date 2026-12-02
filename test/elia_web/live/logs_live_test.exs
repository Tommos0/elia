defmodule EliaWeb.LogsLiveTest do
  use EliaWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Elia.Logs

  require Logger

  setup do
    Logs.clear()
    # LOG-6, LOG-8: the broadcasts that drive the page.
    Logs.subscribe()
    :ok
  end

  # Logs a line and waits until it has been broadcast, so the page (also a
  # subscriber) has it queued before we read the DOM.
  defp log!(message) do
    Logger.warning(message)
    await(message)
  end

  defp await(message) do
    assert_receive {:log_entry, %{message: received}}, 1000
    unless received =~ message, do: await(message)
  end

  # LOG-5, LOG-9
  test "lists captured entries newest first, with a count and their source", %{conn: conn} do
    log!("logs-live: first line")
    log!("logs-live: second line")

    {:ok, view, _} = live(conn, ~p"/logs")

    # LOG-5: the count is of the entries the page shows — and the rest of the
    # partition's tests log into the same buffer from this VM, so what is
    # asserted is that the two agree, from one render, rather than that nothing
    # else was logged in between.
    document = view |> render() |> LazyHTML.from_fragment()
    shown = document |> LazyHTML.query("#log-entries li[data-level]") |> Enum.count()

    assert shown >= 2
    count = document |> LazyHTML.query("#log-count") |> LazyHTML.text() |> String.trim()

    # `refresh/1` reads the buffer twice, so an entry arriving between the two
    # reads is what the "N of M" form reports; what the page must get right
    # either way is the number it shows.
    assert count =~ ~r/^#{shown}( of \d+)? entries$/

    assert has_element?(view, "#log-entries li", "logs-live: first line")
    assert has_element?(view, "#log-entries li", "logs-live: second line")
    assert has_element?(view, "#log-entries li", "warning")
    # LOG-9: the source (module and pid) is shown.
    assert has_element?(view, "#log-entries li", "EliaWeb.LogsLiveTest")
  end

  # LOG-6
  test "updates live as new entries arrive", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/logs")

    # A line logged after the page mounted reaches it without a reload. Whether
    # the buffer was empty at mount is not this test's to say: the rest of the
    # partition's tests log into it from this VM.
    log!("logs-live: appears later")
    assert has_element?(view, "#log-entries li[data-level]", "logs-live: appears later")
  end

  # LOG-7
  test "filters by minimum level", %{conn: conn} do
    record(:info, "info line")
    record(:error, "error line")

    {:ok, view, _} = live(conn, ~p"/logs")
    assert has_element?(view, "#log-entries li", "info line")
    assert has_element?(view, "#log-entries li", "error line")

    render_change(view, "filter", %{"filter" => %{"level" => "error", "query" => ""}})
    refute has_element?(view, "#log-entries li", "info line")
    assert has_element?(view, "#log-entries li", "error line")

    render_change(view, "filter", %{"filter" => %{"level" => "all", "query" => ""}})
    assert has_element?(view, "#log-entries li", "info line")
  end

  # LOG-7
  test "filters by search text", %{conn: conn} do
    record(:info, "Connecting to the database")
    record(:info, "Serving a request")

    {:ok, view, _} = live(conn, ~p"/logs")
    assert has_element?(view, "#log-entries li", "Connecting to the database")

    render_change(view, "filter", %{"filter" => %{"level" => "all", "query" => "DATABASE"}})
    assert has_element?(view, "#log-entries li", "Connecting to the database")
    refute has_element?(view, "#log-entries li", "Serving a request")
  end

  # LOG-8
  test "clears the list from the page", %{conn: conn} do
    log!("logs-live: to be cleared")

    {:ok, view, _} = live(conn, ~p"/logs")
    assert has_element?(view, "#log-entries li", "logs-live: to be cleared")

    render_click(view, "clear")

    refute has_element?(view, "#log-entries li[data-level]")
    assert has_element?(view, "#log-entries-empty")
  end

  defp record(level, message) do
    Logs.record(%{at: DateTime.utc_now(), level: level, message: message, mfa: nil, pid: nil})
    :ok
  end
end
