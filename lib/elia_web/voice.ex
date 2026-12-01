defmodule EliaWeb.Voice do
  @moduledoc """
  The header's voice panel: the state that opens and closes it, the events that
  drive it, and the control and frame it is drawn with (VOICE-1 to VOICE-9).

  Like the chat list and the active chats control it hangs off every page of the
  live session (`EliaWeb.Router`'s `on_mount`), so the control is in the header
  wherever the user is and no page wires anything of its own. The panel frames
  another application — the voice assistant (VOICE-7) — from that application's
  own origin: Elia keeps no session for it, hands it the microphone and nothing
  else (VOICE-6) and serves none of its bytes.
  """

  use EliaWeb, :html

  import Phoenix.LiveView, only: [attach_hook: 4]

  # VOICE-7: the voice app's URL when the configuration names none.
  @default_url "https://stem.wolk.run"

  @doc """
  VOICE-7: the URL the panel frames — the configured one, or the voice app's own
  when the configuration names none. VOICE-8: a URL set to nothing is `nil`,
  which is what draws no control at all.
  """
  def url do
    case Application.get_env(:elia, __MODULE__, []) |> Keyword.get(:url) do
      nil -> @default_url
      url when is_binary(url) -> present(String.trim(url))
      _ -> @default_url
    end
  end

  defp present(""), do: nil
  defp present(url), do: url

  @doc """
  VOICE-1, VOICE-9: the panel's state and events, on every page of the live
  session. It starts closed — a page a navigation opens is a fresh mount — and
  nothing of it is stored.
  """
  def on_mount(:default, _params, _session, socket) do
    socket =
      socket
      |> assign(:voice, %{open: false, url: url()})
      |> attach_hook(:voice_events, :handle_event, &handle_event/3)

    {:cont, socket}
  end

  ## Events

  # VOICE-2, VOICE-3: the control opens the panel and closes it again, and it
  # never navigates — the page beneath is the one the user was on, which is what
  # leaves its state and its scroll as they were.
  defp handle_event("toggle_voice", _params, socket) do
    {:halt, set_open(socket, not socket.assigns.voice.open)}
  end

  # VOICE-4: Escape closes it, when the focus is on Elia's own page.
  defp handle_event("close_voice", _params, socket) do
    {:halt, set_open(socket, false)}
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp set_open(socket, open) do
    assign(socket, :voice, %{socket.assigns.voice | open: open})
  end

  ## Markup

  attr :state, :map, required: true, doc: "the panel's state (VOICE-1)"

  # VOICE-1, VOICE-8: the header's control — drawn like the page links beside
  # it, and not drawn at all when the configuration names no URL.
  def control(assigns) do
    ~H"""
    <button
      :if={@state.url}
      type="button"
      id="voice-toggle"
      phx-click="toggle_voice"
      aria-expanded={to_string(@state.open)}
      title="Stem"
      class="flex items-center gap-1.5 rounded-lg p-2 text-sm transition hover:bg-base-200 sm:px-3 sm:py-1.5"
    >
      <.icon name="hero-microphone" class="size-4" />
      <span class="sr-only sm:not-sr-only">Stem</span>
    </button>
    """
  end

  attr :state, :map, required: true, doc: "the panel's state (VOICE-2)"

  # VOICE-2, VOICE-3, VOICE-5: the panel fills what the header leaves, over the
  # page — the drawer and its backdrop included — and holds the frame only while
  # it is open, so closing it is what unloads the voice app.
  def panel(assigns) do
    ~H"""
    <div
      :if={@state.open && @state.url}
      id="voice-panel"
      phx-window-keydown="close_voice"
      phx-key="Escape"
      class="absolute inset-0 z-40 bg-base-100"
    >
      <%!-- VOICE-6: the microphone is the one thing delegated to the frame; a
      voice app inside it can listen. --%>
      <iframe
        id="voice-frame"
        src={@state.url}
        title="Stem"
        allow="microphone"
        class="h-full w-full border-0"
      ></iframe>
    </div>
    """
  end
end
