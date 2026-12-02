# Voice panel

Status: Implemented

Stem — the voice assistant on this machine, served at `https://stem.wolk.run` —
has a web UI of its own, and the user wants it beside Elia rather than in a tab
of its own. The panel is a switch and not an integration: a control in Elia's
header shows the voice app in a frame that fills the area below the header, and
the same control takes it away again, leaving the page underneath exactly as it
was — the chat the user was reading is still there, scrolled where they left it,
because nothing navigated. Elia learns nothing about what the voice app is or
does: the frame is that app's own page from its own origin, so the two
applications' code stays apart, and Elia is a way to look at it, never a proxy.
What lets the frame load at all is the voice app's own answer — its
`frame-ancestors` policy must name Elia's origin — and that is the voice app's
business, not Elia's.

## Requirements

- **VOICE-1** Every page of the live session draws the header's voice control,
  `#voice-toggle`, labelled "Stem".
- **VOICE-2** Pressing the control shows the voice panel: a frame of the
  configured URL filling the area below the header, with the header still drawn
  above it, its own controls still usable, and the menus it opens above the
  frame too (UI-116).
- **VOICE-3** Pressing the control while the panel is open closes it, and the
  page beneath is the page that was there: it is not navigated, and its state,
  its content and its scroll position are unchanged.
- **VOICE-4** Escape pressed on Elia's own page closes the panel while it is
  open; a key pressed with the focus inside the frame is the voice app's own and
  reaches no binding of Elia's.
- **VOICE-5** The frame is in the page only while the panel is open, so a page
  whose panel was never opened requests nothing from the voice app.
- **VOICE-6** The frame is given the microphone (`allow="microphone"`), so the
  voice app can listen from inside it.
- **VOICE-7** The URL the frame loads is the configured one, `config :elia,
  EliaWeb.Voice, url:`, read from `ELIA_VOICE_URL` and defaulting to
  `https://stem.wolk.run`.
- **VOICE-8** With the configured URL empty — `ELIA_VOICE_URL` set to nothing —
  no voice control is drawn, and the header is otherwise as it is without this
  feature.
- **VOICE-9** A page a navigation opens starts with the panel closed, whatever
  the panel was on the page left behind.

## Configuration

- `config :elia, EliaWeb.Voice, url:` — the voice app's URL, set from
  `ELIA_VOICE_URL` in `config/runtime.exs` and defaulting to
  `https://stem.wolk.run` (VOICE-7). Set to nothing: no control (VOICE-8).

## Out of scope

- Proxying the voice app through Elia's origin. Elia serves its own pages and
  nothing of the voice app's; the frame is a request the browser makes to the
  voice app itself.
- The voice app's own policy, cookies and session, and whether it answers a
  frame at all: its `frame-ancestors`, its `X-Frame-Options` and its sign-in are
  the voice app's to decide, and a panel that stays empty is that answer rather
  than a fault of Elia's.
- Embedding any other page or app, and a voice URL per chat or per project.

## Implementation

- `lib/elia_web/voice.ex` — the panel's state, its events and its markup,
  registered on every page of the live session as the other header controls are.
- `lib/elia_web/components/layouts.ex` — the header control and the panel in the
  shell below the header.
- `lib/elia_web/router.ex` — the live session's `on_mount`.
- `config/runtime.exs` — `ELIA_VOICE_URL`.

## Tests

- `test/elia_web/browser/voice_layering_test.exs` — the header's menus and
  their backdrop above the frame while the panel is open (UI-116), a browser
  test, so it runs with `ELIA_BROWSER_TESTS=1` (BROWSER-5).
- `test/elia_web/live/voice_panel_test.exs` — the control on a page that does
  not wire it, showing and closing the panel, the page beneath left alone,
  Escape, the frame's absence while closed and its microphone, the URL from the
  configuration, and no control at all with an empty one (VOICE-1 to VOICE-9).
