# Frontend: CSS, JS and components

Read this before touching `assets/`, `lib/elia_web/components/`, or templates' styling.

Files: styles in `assets/css/app.css`, JS in `assets/js/app.js`, shared components in `lib/elia_web/components/core_components.ex`, layouts in `lib/elia_web/components/layouts.ex`. `lib/elia_web/live/chat_live.ex` is the reference LiveView.

## Tailwind and CSS

- Tailwind v4 needs no `tailwind.config.js`. `app.css` uses this import syntax, which you must keep:

      @import "tailwindcss" source(none);
      @import "phoenix-colocated/elia/colocated.css";
      @source "../css";
      @source "../js";
      @source "../../lib/elia_web";

- daisyUI is loaded as a plugin in `app.css` and is available. Prefer Tailwind utilities for custom layout, and match the existing components and styles first.
- **Never** use `@apply` in raw CSS.
- The theme is the `data-theme` attribute on `<html>` (`light` or `dark`), set by
  the root layout's own script from the stored preference or the system's, and
  `app.css` defines the variant for it —
  `@custom-variant dark (&:where([data-theme=dark], [data-theme=dark] *))` — so a
  `dark:` utility is how a colour that differs by theme is written. The palette
  itself is the two daisyUI theme blocks in `app.css` (`--color-primary`,
  `--color-base-content`, …); the dark theme's primary is blue where its
  `base-content` is the off-white text colour, which is what a control that has
  to be tinted *and* off-white in dark mode wants (`text-primary
  dark:text-base-content`).
- A class is only in the stylesheet once the assets have been rebuilt
  (`mix assets.build`, or the dev watchers in `config/dev.exs`). A deploy
  rebuilds the live tree's front end itself — installing the trunk's Node
  packages and running the build (DEPLOY-19) — but that reaches a *page* only
  when the browser reloads, and a page that was already open keeps the
  stylesheet it loaded while a hot reload patches new markup into it (HOT-8). A *new* class therefore must never be what keeps the layout on screen — a height, a `min-height: 0` that lets a pane shrink — because the page gets the new markup and no rule for it: that belongs in the element's own markup (`style`), as `#app-shell`'s height is (UI-78). For the same reason, never hide or overlay something with a *new* rule, or keep it hidden by one (IMG-7).
- Keep the UI usable and consistent with the existing pages. Use transitions and hover states where they help (buttons, lists), and give loading and empty states.

## JS

- Only the `app.js` and `app.css` bundles are supported.
- You can't reference an external `src` or `href` in the layouts. Import vendor dependencies into `app.js` or `app.css`.
- A vendored package under `assets/node_modules/` ships minified: grepping `@xterm/xterm/lib/xterm.js` prints one line of hundreds of kilobytes into the transcript and answers nothing. Read the package's `src/` where it ships one (`@xterm/xterm` does) or its `typings/*.d.ts` instead.
- **Never** write inline `<script>` tags in templates. Use a colocated hook (see `docs/agents/phoenix-liveview.md`). The one script written by hand is in the root layout's head (`components/layouts/root.html.heex`), which applies a preference while the page is parsed rather than after it: the theme, and the UI scale (CONF-30–CONF-35). A hook runs only once the bundle has loaded, so a preference applied there would be painted at the old value first and jump.

## Layers

Overlays have a fixed order (UI-94): the chat list's backdrop is `z-20`, the
drawer (`#chats-drawer`, and the chat page's `#sidebar`) `z-30`, and the menus
the header opens (`#project-menu`, `#active-chats-menu`) `z-40` — so a menu a
user is choosing from is above a drawer that is open at the same time, rather
than behind it (which is how they are stacked in the tree: same `z-index`,
later wins). The image viewer is the exception, `z-50` over the whole page
(IMG). A new panel that must sit over the drawer goes above `z-30`; one that
belongs under a header menu goes below `z-40`.

The header is a layer of its own — `relative z-50` on `<header>` (UI-116) —
and that is not decoration: the voice panel (`#voice-panel`, VOICE-2) is a
`z-40` layer inside `main`, and `main` comes *after* the header in the tree, so
at the same `z-index` the frame wins and the menus the header drops over the
page are painted behind it — which is how "the dropdowns come out behind Stem's
iframe" happened. Anything else that overlays the page from `main` belongs
below the header's layer for the same reason, and an overlay that must cover
the header too — the image viewer, a modal, the toasts — stays after it in the
tree, where a later `z-50` still wins.

## Components and icons

- Wrap LiveView templates in `<Layouts.app flash={@flash}>`. (`Layouts` is aliased in `lib/elia_web.ex`.) There's no auth, so no `current_scope` is passed.
- **Never** call `<.flash_group>` outside `layouts.ex`.
- Use `<.icon name="hero-x-mark" class="w-5 h-5"/>` for icons. Never use `Heroicons` modules.
- Use `<.input>` from `core_components.ex` for form inputs. If you pass your own `class`, no default classes are inherited, so your classes must style the input fully.

## UI previews

- `bin/preview <path>…` screenshots a page whole, but a page that scrolls is
  only captured as far as the viewport: what is below it is not in the picture,
  however tall `full_page` claims to be. A long page — a project's own page with
  30 chats under its header — hides its lower sections unless the viewport is
  made tall enough: `ELIA_PREVIEW_HEIGHT=2600 bin/preview /p/harness`.

- A mark that is only a few pixels wide — a status icon beside a chat's title —
  is invisible in a whole-page picture at 1x, and `screenshot/3` takes no `clip`
  (only `assert_screenshot` does), so there is nothing to crop with. A throwaway
  `@tag :preview` test in `test/elia_web/browser/` is the way to look closely: a
  `PhoenixTest.Playwright.Case` whose `setup_all` puts
  `viewport: %{width: 430, height: 150}` (or `1280x560` for the sidebar) and
  `device_scale_factor: 4.0` — a **float**; an integer is refused — into
  `:browser_context_opts`, with `color_scheme: :dark` (the **atom**, not
  `"dark"`), then `visit` and `screenshot`. It needs `ELIA_BROWSER_TESTS=1` (the
  Playwright pool is started only then) and its own `ELIA_TEST_PORT`, and it
  writes where `ELIA_PREVIEW_DIR` points. Take the same picture twice — once with
  the thing present and once without — since a glyph that was there all along
  (the title-edit affordance beside a chat's title) reads as the new mark
  otherwise. Pictures copied into `tmp/preview/` are served by the preview route,
  so a zoomed one can go into a reply beside the whole-page ones.
- A state only an interaction reaches — the voice panel open (VOICE-2), a menu
  dropped from the header — is not a page `bin/preview` can ask for: it visits
  and screenshots, it does not click. The throwaway `@tag :preview` test above is
  that picture: `visit`, `click` what opens the state, then `screenshot`.
- A second `bin/preview` run in the same worktree fails where the first
  succeeded, and it is not the settings database (that one is a per-run temp
  dir): the sample chats a preview seeds are saved in the workspace's own
  `.elia/sessions`, so the second run's `Elia.Preview.start_question/0` finds the
  question chat of the first run still saved, its message is refused
  (`{:error, :busy}`) and the run reports one failure and writes no picture.
  Clear them first — `rm -rf .elia/sessions` — and the run seeds them again.

- A preview writes its pictures into the `tmp/preview/` of the tree it ran in —
  the chat's worktree — and the route that serves them
  (`/preview/<chat id>/<file>`) looks there first and then in the chat's own
  folder (PREVIEW-7, `Elia.Preview.path/3`). Removing the worktree once the work
  is merged therefore kills the links already given to the user: copy the files
  to the project's own `tmp/preview/` first, or leave the worktree until they
  have looked.

- Which is what a chat's own look needs: `view_image` resolves a relative path
  against the chat's working directory (WD-13), so a chat `cd`'d into its worktree
  reads the preview it just took as `tmp/preview/<file>.png`.

## A page in a frame

`EliaWeb.Voice` frames the voice app — Stem — below the header
(`specs/voice-panel.md`, VOICE-1 to VOICE-9). Two things it taught, in case
another page ever frames something:

- The `<iframe>` needs `allow="microphone"` or the microphone never opens inside
  it, whatever the framed app asks for; Elia sets no `permissions-policy` of its
  own that would veto it.
- What the framed app must permit is its own `frame-ancestors`: Stem's
  `content-security-policy` was Phoenix's default, `frame-ancestors 'self'`, so
  `elia.wolk.run` framing `stem.wolk.run` is refused until that app names
  Elia's origin. That is the other project's change, not Elia's.
- Both apps behind the same Cloudflare tunnel is what makes Stem's session
  cookie work in the frame: `*.wolk.run` is one site, so its `SameSite=Lax` is
  sent there, and its LiveView socket connects as usual.
- A framed app on a phone is a context of its own: in an installed app on
  Android the frame's `AudioContext` stays suspended, so `getUserMedia` and the
  worklet both succeed, the button says Stop and the capture still posts
  nothing — a flat level meter, no transcript, nothing in the log. Handing over
  the microphone is all the panel can do; the framed app has to resume its own
  context and say what happened when it cannot (Stem's XPORT-12, XPORT-13,
  `specs/voice-panel.md` out of scope).
