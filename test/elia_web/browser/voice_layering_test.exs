defmodule EliaWeb.VoiceLayeringTest do
  @moduledoc """
  The header's own layer over the voice panel (UI-116 in `specs/chat-ui.md`,
  VOICE-2 in `specs/voice-panel.md`), in a real headless Chromium (BROWSER-1,
  BROWSER-5, BROWSER-7). Which of two layers is painted on top is the browser's
  answer, not the server's: `Phoenix.LiveViewTest` reads the markup and never
  the painting, and a frame is exactly the layer a menu inside the header ends
  up behind when the header has no layer of its own — the panel is a `z-40`
  layer inside `main`, which comes after the header in the tree.

  A browser test, so it runs with `ELIA_BROWSER_TESTS=1` (BROWSER-5):

      mix assets.build
      ELIA_BROWSER_TESTS=1 mix test --only real_browser test/elia_web/browser/voice_layering_test.exs
  """

  use EliaWeb.BrowserCase

  # UI-116: the panel frames this app's own sessions page rather than Stem, so
  # the frame loads without a network and no request leaves the machine — what
  # is asked here is where the frame is painted, not what it shows.
  @frame "/sessions"

  setup do
    previous = Application.get_env(:elia, EliaWeb.Voice)
    Application.put_env(:elia, EliaWeb.Voice, url: @frame)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:elia, EliaWeb.Voice, previous),
        else: Application.delete_env(:elia, EliaWeb.Voice)
    end)

    :ok
  end

  # UI-116: the menu's own centre, what the browser paints there, and whether
  # the frame really is under that point — so the answer is a claim about the
  # frame rather than about empty space beside it.
  @menu_over_frame """
  (selector) => {
    const menu = document.querySelector(selector);
    const panel = document.querySelector("#voice-panel");
    const frame = document.querySelector("#voice-frame");
    if (!menu || !panel || !frame) return {menu: !!menu, panel: !!panel, frame: !!frame};

    const box = menu.getBoundingClientRect();
    const point = {x: box.left + box.width / 2, y: box.top + box.height / 2};
    const top = document.elementFromPoint(point.x, point.y);
    const covers = (el) => {
      const r = el.getBoundingClientRect();
      return r.width > 0 && r.height > 0 &&
        r.left <= point.x && point.x <= r.right &&
        r.top <= point.y && point.y <= r.bottom;
    };

    return {
      menu: true,
      panel: true,
      frame: true,
      point: {x: Math.round(point.x), y: Math.round(point.y)},
      menuBox: {
        left: Math.round(box.left),
        top: Math.round(box.top),
        right: Math.round(box.right),
        bottom: Math.round(box.bottom)
      },
      frameCoversPoint: covers(frame),
      panelCoversPoint: covers(panel),
      top: top ? top.id || top.tagName : null,
      onTop: top !== null && menu.contains(top)
    };
  }
  """

  # UI-116: what is painted at the middle of the frame, where the page beneath
  # the panel would be.
  @frame_centre """
  (() => {
    const frame = document.querySelector("#voice-frame");
    if (!frame) return {frame: false};
    const box = frame.getBoundingClientRect();
    const top = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2);
    return {frame: true, top: top ? top.id || top.tagName : null};
  })()
  """

  # UI-116: with the panel open, the project switcher's menu drops over the
  # frame. Without the header's own layer the frame is painted over the menu,
  # and every project in it is unreachable behind an iframe.
  test "the header's project menu is drawn over the voice panel (UI-116)", %{conn: conn} do
    conn =
      conn
      |> visit("/")
      |> open_panel()
      |> click("#project-switcher")
      |> wait_for(
        "window.document.querySelector('#project-menu') !== null",
        "the project menu to open"
      )

    evaluate(conn, @menu_over_frame, [is_function: true, arg: "#project-menu"], fn layering ->
      assert layering["menu"] and layering["panel"] and layering["frame"],
             "the menu, the panel or the frame is not on the page: #{inspect(layering)}"

      assert layering["frameCoversPoint"],
             "the frame does not reach the menu's own centre, so this asserts nothing: " <>
               "#{inspect(layering)}"

      assert layering["onTop"],
             "#{layering["top"]} is drawn over the project menu (UI-116): #{inspect(layering)}"
    end)
  end

  # UI-116: the active chats control's menu too, and the backdrop it draws with
  # it — which is what makes a press on the frame close the menu, the way a
  # press anywhere else outside it does.
  test "the active chats menu and its backdrop are drawn over the voice panel (UI-116)", %{
    conn: conn
  } do
    conn =
      conn
      |> visit("/")
      |> open_panel()
      |> click("#active-chats-toggle")
      |> wait_for(
        "window.document.querySelector('#active-chats-menu') !== null",
        "the active chats menu to open"
      )

    conn =
      evaluate(
        conn,
        @menu_over_frame,
        [is_function: true, arg: "#active-chats-menu"],
        fn layering ->
          assert layering["menu"] and layering["panel"] and layering["frame"],
                 "the menu, the panel or the frame is not on the page: #{inspect(layering)}"

          assert layering["frameCoversPoint"],
                 "the frame does not reach the menu's own centre, so this asserts nothing: " <>
                   "#{inspect(layering)}"

          assert layering["onTop"],
                 "#{layering["top"]} is drawn over the active chats menu (UI-116): " <>
                   "#{inspect(layering)}"
        end
      )

    # UI-116: the backdrop is over the frame, so the frame does not take the
    # press — the backdrop does, and the menu closes.
    evaluate(conn, @frame_centre, fn centre ->
      assert centre["frame"], "the frame is not on the page: #{inspect(centre)}"

      assert centre["top"] == "active-chats-backdrop",
             "#{centre["top"]} is painted over the frame, not the menu's backdrop (UI-116)"
    end)

    conn |> click("#active-chats-backdrop") |> refute_has("#active-chats-menu")
  end

  # UI-116: the panel is opened the way a user opens it, and it is on the page
  # before anything is asked about its layer.
  defp open_panel(conn) do
    conn
    |> click("#voice-toggle")
    |> wait_for(
      "window.document.querySelector('#voice-frame') !== null",
      "the voice panel to open"
    )
  end

  defp wait_for(conn, expression, message, timeout \\ 5_000) do
    evaluate(
      conn,
      """
      new Promise(resolve => {
        const until = Date.now() + #{timeout}
        const check = () => {
          if (#{expression}) return resolve(true)
          if (Date.now() > until) return resolve(false)
          setTimeout(check, 25)
        }
        check()
      })
      """,
      [timeout: timeout + 1_000],
      fn reached -> assert reached, "#{message} (within #{timeout}ms)" end
    )
  end
end
