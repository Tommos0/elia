defmodule EliaWeb.VoicePanelTest do
  use EliaWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias EliaWeb.Voice

  # The header's voice panel (`specs/voice-panel.md`, VOICE-1 to VOICE-9): the
  # header's control frames the voice app below the header without leaving the
  # page. The URL is configuration, so every test states the one it wants, and
  # the suite's own value is put back afterwards.

  @url "https://voice.example.test/"

  setup do
    previous = Application.get_env(:elia, Voice)
    Application.put_env(:elia, Voice, url: @url)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:elia, Voice, previous),
        else: Application.delete_env(:elia, Voice)
    end)

    :ok
  end

  # VOICE-1: a page that wires nothing of its own — the sessions page, which is
  # no chat's — still has the control, and nothing of the voice app in it yet.
  test "the header carries the control on a page that wires nothing", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/sessions")

    assert has_element?(view, "#voice-toggle")
    assert has_element?(view, "#voice-toggle[aria-expanded='false']")
    assert has_element?(view, "#voice-toggle", "Stem")

    # VOICE-5: nothing is requested from the voice app until the panel opens.
    refute has_element?(view, "#voice-panel")
    refute has_element?(view, "#voice-frame")
  end

  # VOICE-2, VOICE-5, VOICE-6: the control shows the panel — a frame of the
  # configured URL, given the microphone — and the header stays drawn above it,
  # its own control saying the panel is open.
  test "the control shows the configured voice app in a frame that may use the microphone",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/sessions")

    view |> element("#voice-toggle") |> render_click()

    assert has_element?(view, "#voice-panel")
    assert has_element?(view, "#voice-frame[src='#{@url}']")
    assert has_element?(view, "#voice-frame[allow='microphone']")
    assert has_element?(view, "#voice-toggle[aria-expanded='true']")

    # VOICE-2: the header is above the panel, its own controls still there.
    assert has_element?(view, "header #voice-toggle")
    assert has_element?(view, "header #settings-link")
  end

  # VOICE-3: pressing it again closes the panel and leaves the page that was
  # there — the same LiveView, its own content still in place, nothing navigated.
  test "closing the panel leaves the page beneath it as it was", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/sessions")

    assert has_element?(view, "#session-count")

    view |> element("#voice-toggle") |> render_click()
    assert has_element?(view, "#voice-panel")

    view |> element("#voice-toggle") |> render_click()

    refute has_element?(view, "#voice-panel")
    assert view.module == EliaWeb.SessionsLive
    assert has_element?(view, "#session-count")
    assert render(view) =~ "Sessions"
  end

  # VOICE-4: Escape, pressed on Elia's own page, closes the panel too.
  test "Escape closes the panel", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/sessions")

    view |> element("#voice-toggle") |> render_click()
    assert has_element?(view, "#voice-panel")

    render_keydown(view, "close_voice", %{"key" => "Escape"})

    refute has_element?(view, "#voice-panel")
  end

  # VOICE-7: the frame loads the configured URL, whatever it is.
  test "the frame loads the configured URL", %{conn: conn} do
    Application.put_env(:elia, Voice, url: "https://another.example.test/voice")

    {:ok, view, _html} = live(conn, ~p"/sessions")
    view |> element("#voice-toggle") |> render_click()

    assert has_element?(view, "#voice-frame[src='https://another.example.test/voice']")
  end

  # VOICE-8: a URL set to nothing draws no control at all, and the header is
  # otherwise the one it is without the feature.
  test "no URL configured, no control", %{conn: conn} do
    Application.put_env(:elia, Voice, url: "")

    {:ok, view, _html} = live(conn, ~p"/sessions")

    refute has_element?(view, "#voice-toggle")
    refute has_element?(view, "#voice-panel")
    assert has_element?(view, "#settings-link")
  end

  # VOICE-9: nothing of the panel is stored, so a page mounted after it was open
  # starts with it closed.
  test "a page mounted after the panel was open starts with it closed", %{conn: conn} do
    {:ok, first, _html} = live(conn, ~p"/sessions")
    first |> element("#voice-toggle") |> render_click()
    assert has_element?(first, "#voice-panel")

    {:ok, second, _html} = live(conn, ~p"/system")

    refute has_element?(second, "#voice-panel")
    assert has_element?(second, "#voice-toggle[aria-expanded='false']")
  end
end
