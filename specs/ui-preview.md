# UI preview

Status: Implemented

A chat's UI changes are invisible to the running app until the user deploys
them (DEPLOY-8), which is a heavy loop for a tweak to a template, a class or a
hook. A **preview** closes that loop: it boots the chat's own code, drives a
real headless Chromium over the pages asked for, writes a PNG per page, and
hands back a link for each one, so the pictures appear in the chat itself.

It is the browser layer of `specs/browser-tests.md` pointed at pages instead of
assertions (BROWSER-1 - BROWSER-7), which is what makes it possible at all: the
test env server in the same BEAM node serves the workspace's own compiled code
with `Elia.FakeLLM` answering model calls, so nothing is deployed and no API key
is involved. The app the preview shows is that workspace's own, whose data is
its own too — empty, except for the sample chats a preview seeds so the pages
have something to render.

## Requirements

### Running a preview (`bin/preview`)

- **PREVIEW-1** `bin/preview [path …]` runs from the chat's workspace — the
  folder of the project the chat belongs to, which for a chat in Elia's own
  project is the live tree (DEPLOY-1), or the worktree such a chat made for
  itself when its code is there (DEPLOY-28) — and previews `/` and
  `@chat` when no path is given. It builds the assets first — a preview must
  never show a stale CSS or JS bundle (BROWSER-6) — and then boots the
  workspace's own code as the test env app: the endpoint listens on
  `ELIA_PREVIEW_PORT` (default `4010`), `Elia.FakeLLM` answers model calls, and
  no API key, live settings database or saved conversation is involved
  (BROWSER-3, BROWSER-7, ISOL-5).
- **PREVIEW-2** While it runs, the app's workspace root and live-tree root are
  pointed at the workspace the preview runs in, so the pages show *that* chat's
  code and files, and the preview's own data (`.elia`, gitignored) stays under
  it. A preview never reads or writes the live tree's `.elia`.
- **PREVIEW-3** It drives the pinned headless Chromium of the browser layer
  (BROWSER-1, BROWSER-2) with a viewport of `ELIA_PREVIEW_WIDTH` ×
  `ELIA_PREVIEW_HEIGHT` (default 1280 × 900, so a narrow width previews the
  small-screen layout), waits up to `ELIA_PREVIEW_TIMEOUT` milliseconds for a
  page to load (default 10000, since the first visit of a chat page starts that
  chat's session before it answers) and then waits `ELIA_PREVIEW_WAIT`
  milliseconds after load (default 500) so client hooks have run. It captures
  the whole scrollable page.
- **PREVIEW-13** It emulates the colour scheme `ELIA_PREVIEW_THEME` names —
  `dark` or `light` — through the browser's `prefers-color-scheme`, which the
  app's theme script follows when no theme is stored (`data-theme="dark"`).
  Unset or anything else leaves the browser's own default. So a preview can
  show the dark theme (CONF-17), or the light one on a machine set to dark.
- **PREVIEW-4** It writes one PNG per path under `tmp/preview/` in that
  workspace (gitignored), named `<n>-<slug>.png`: `n` is the path's position in
  the arguments and the slug is the path with anything that isn't a letter or
  digit turned into `-` (`/` becomes `root`). The names are deterministic, so a
  later run of the same path replaces the picture the chat already links to.
- **PREVIEW-5** It prints a report for the agent to use: one line per path with
  the file path and its Markdown image link
  (`![<path>](/preview/<chat id>/<file>)`), the chat id the command was given
  (`$ELIA_CHAT_ID`, SHELL-14), then the
  console messages and uncaught page errors the page logged, which are reported
  and never fail the run — a preview is not a test. Where there is no chat to
  link through — a preview run by hand, with no `$ELIA_CHAT_ID` — the report
  says so instead of a URL
  the running app couldn't serve (PREVIEW-7).
- **PREVIEW-6** A preview is excluded from the default test run like the
  browser tests (BROWSER-5): `bin/preview` runs it through the browser layer's
  case, tagged `:preview`, so `mix test`, `mix precommit` and a
  deploy's suite never start a browser. Failures say what to fix instead of
  reading as assertions: a missing `assets/node_modules` is installed first
  (PREVIEW-14) and, if that is not possible, names `npm install` in that
  workspace, a missing user-wide Playwright CLI is named by the browser layer's
  own check before the driver starts (BROWSER-10, BROWSER-2), and a missing
  asset says to build it (BROWSER-6).
- **PREVIEW-14** `bin/preview` installs the workspace's own packages before it
  builds the assets: when the workspace's `assets/node_modules` lacks what the
  bundle imports — which a worktree a chat made for itself has only if the chat
  copied the live tree's `assets/node_modules` in (DEPLOY-29), since
  `assets/node_modules` is gitignored (BROWSER-2) — it runs the package install
  for *that* workspace's own `assets/package.json` (`npm install`, Node ≥ 20),
  so a new chat previews with no separate setup step. Playwright is not part of
  that install: the CLI is user-wide (BROWSER-2), so a preview neither
  installs nor downloads one per worktree. It installs only when it is missing
  and needs the network to do so, like the asset toolchain a fresh worktree
  downloads (PREVIEW-1); an install that fails ends the run with the command it
  ran and the workspace it ran in.

### The sample chats the preview seeds

Pages without content are hard to judge, so a preview seeds them. They go into
the workspace's own data (PREVIEW-2), through the app's own persistence, so the
live tree's saved chats are never touched.

- **PREVIEW-10** Before it takes any picture, a preview saves a sample chat with
  `Elia.Store.save/3` (STORE) and `Elia.LLM.Message` blocks: a user message, an
  assistant reply with Markdown (heading, list, table, fenced code block, link),
  a `shell` tool call with its output, a failed tool call with its error output,
  and a reasoning block — the pieces a transcript renders (UI-8, UI-15, UI-16,
  UI-20, UI-29). The reply mentions a file of the workspace in inline code, so
  the picture shows a linked mention in a reply (FLINK-1). It cites a
  requirement of the workspace's own corpus, in inline code and in prose, so the
  picture shows a citation (CITE-1). It holds a
  `spawn_task` call with its brief too, so a picture shows a sub-task's call is
  the ordinary tool call it is (UI-43). A user message in it
  carries uploaded files, so the picture shows the chips a message with
  attachments shows (UPLOAD-12). It is a named chat:
  it carries a title of its own (TITLE-1) and its transcript holds the
  `set_title` call that named it (TITLE-5), so its row, its page title and its
  card are the ones a chat the agent named shows (UI-72).
- **PREVIEW-11** The sample chat has the fixed id `preview`, so `/c/preview` is
  the same page on every run and its picture's file name never changes
  (PREVIEW-4). The path `@chat` in a preview's arguments means `/c/preview`, and
  the report (PREVIEW-5) prints that path. `@ask` means the paused-question
  chat's path instead (PREVIEW-15).
- **PREVIEW-12** The sample chat is a saved chat, not a running turn: states
  that exist only while a turn runs (working, streaming, awaiting approval) are
  not in it. The one such state a preview does show — a turn paused on a
  question — belongs to the second sample chat of PREVIEW-15.
- **PREVIEW-15** A preview also seeds a chat whose turn is paused on a question,
  so a picture can show what the user is asked to click (UI-75, ASK-2 - ASK-4):
  the question card with its option buttons, and the chat shown as waiting for
  an answer (ASK-10). It is seeded like the sample chat (PREVIEW-2): the chat's
  id and path are fixed (`preview-question`, `/c/preview-question`), so its
  picture's file name never changes either (PREVIEW-4), and the question and its
  options are the fixed sample input `Elia.Preview.question_input/0` — one
  question and a few short options. Its turn is a real one: the preview starts
  the chat through the app's own agent (`Elia.Agent`) and answers the model call
  with the browser layer's scripted provider (BROWSER-3), so the page renders
  the wait itself and nothing is stubbed in a template. The preview waits until
  that chat is awaiting an answer before it visits the page, so a picture never
  catches the turn mid-flight.

- **PREVIEW-17** A preview also gives one sample chat a terminal that is
  running, so a picture shows the mark a chat whose terminal is running carries
  (UI-111, TERM-41) rather than the feature being reasoned about. It is a real
  session started through the app's own `Elia.Terminal` (TERM-1) in the
  workspace the preview runs in, on a command that keeps running, and the chat
  is an ordinary sample chat with a fixed id (`preview-terminal`) and a title of
  its own, saved after the sample chat of PREVIEW-10 so it is the newest one and
  a picture of the dashboard shows it on the "Continue" card as well as in
  "Recent chats" (DASH-3, DASH-7). Where no terminal can run — a machine without
  tmux (TERM-29) — the chat is saved without one and the mark is simply absent
  from the picture.

- **PREVIEW-16** A preview also seeds more chats than the chat list's first page
  (UI-4) holds, so what the list does with them is seen in a picture rather than
  reasoned about: the "Load more chats" button (UI-84) where it sits below the
  list, and the page it loads. They are ordinary sample chats, saved the same
  way as the sample chat (PREVIEW-2, PREVIEW-10) with a fixed id and a title of
  their own each, and they are saved *before* it, so the sample chat the picture
  is of is still in the list its page opens (STORE-12 order, at the top of it).
  Like the rest of the sample data they belong to the workspace the preview runs
  in (PREVIEW-2), and no chat anybody started is involved.

- **PREVIEW-18** A preview also seeds a chat with sub-tasks of its own, so a
  picture shows the dropdown they sit behind and the count its trigger carries
  (UI-112, UI-113) rather than the feature being reasoned about. The parent is an
  ordinary saved chat with a fixed id (`preview-parent`) and a title of its own,
  and two such chats name it as the parent in the metadata `spawn_task` writes
  (STORE-16, STORE-17), each with a fixed id (`preview-task-1`,
  `preview-task-2`) and a title of its own. The parent's transcript holds an
  `await_task` call (SUBTASK-27) naming the first of them, so the picture shows
  the link that call's card carries (UI-114). The parent is saved after the chats
  of PREVIEW-16 and before the sample chat, so a picture of its page —
  `@subtasks`, the path `/c/preview-parent` — has it near the top of the list,
  with its dropdown closed under it (UI-112), while the sample chat stays the
  newest one (PREVIEW-16). Like the rest of the sample data they belong to the
  workspace the preview runs in (PREVIEW-2).

- **PREVIEW-19** A preview also seeds a chat whose jail is off, so a picture
  shows the mark a chat whose commands run unjailed carries (ISOL-41, UI-115)
  rather than the feature being reasoned about. It is an ordinary saved chat with
  a fixed id (`preview-unjailed`) and a title of its own, saved with the rest of
  the sample chats (PREVIEW-2, PREVIEW-10) and *before* the sub-tasks' parent —
  which keeps its place near the top of the list (PREVIEW-18) — and before the
  sample chat, so the sample chat is still the newest one (PREVIEW-10) and the
  chat with a terminal running is newer still (PREVIEW-17), while this one is
  among the rows a picture
  of the dashboard shows under "Recent chats" (DASH-7) and in the chat list's
  first page (UI-4). Its path is also an argument a preview takes (`@unjailed`,
  PREVIEW-11).

### Showing a preview in the chat

- **PREVIEW-7** The running app serves an image a preview wrote:
  `GET /preview/<chat id>/<file>` returns the file from the `tmp/preview/` of
  the tree that chat's previews go in — the worktree it made for itself, at
  `<its project's folder>/tmp/worktrees/<chat id>/tmp/preview/` (DEPLOY-28), or
  its workspace's own `<its project's folder>/tmp/preview/` when it has none —
  and nothing else is reachable. The chat id must be valid
  (`Elia.Store.valid_id?/1`), the file a single path segment with an image
  extension (`.png`, `.jpg`, `.jpeg`, `.webp`), and the resolved path must stay
  inside that `tmp/preview/` directory: any other id, path, extension or a
  missing file is a 404 — never a listing, never a directory, never a file from
  elsewhere in the workspace. The response carries `cache-control: no-cache`, so
  a re-run of a preview shows the new picture and not a cached one.
- **PREVIEW-8** An image in an assistant message (UI-25, UI-27) is shown, not
  linked: it scales down to at most the transcript's width, keeps rounded
  corners and a border like a card, and clicking it opens it at full size in the
  viewer over the chat (IMG-1 in `specs/image-viewer.md`), never in a new tab. A
  screenshot therefore appears in the chat as the agent's reply, with no deploy
  and no page of its own.

### The workflow

- **PREVIEW-9** The agent's instructions say how a UI change is shown: after
  changing a template, a stylesheet (`assets/css/`), a hook or another
  client-side file, run a preview and put its image links in the reply, since
  the user cannot see the change in the running app until they deploy it. The
  wording lives in `AGENTS.md`. By default a
  preview for that purpose is taken in the dark theme at the width of a typical
  phone — `ELIA_PREVIEW_THEME=dark` with `ELIA_PREVIEW_WIDTH=430` (PREVIEW-3) —
  and a light or desktop picture is taken as well only when the change is about
  that.

## Configuration

```sh
bin/preview                      # the empty state and the sample chat
bin/preview @chat                # just the sample chat
bin/preview @ask                 # the chat whose turn is paused on a question
bin/preview / /files /settings   # three pages, three PNGs, three links
ELIA_PREVIEW_THEME=dark ELIA_PREVIEW_WIDTH=430 bin/preview @chat  # the agent's default
ELIA_PREVIEW_WIDTH=390 bin/preview @chat   # the small-screen layout
ELIA_PREVIEW_THEME=dark bin/preview @chat  # the dark theme
ELIA_PREVIEW_TIMEOUT=20000 bin/preview @chat  # a slow first load
```

| Variable | Default | Meaning |
| --- | --- | --- |
| `ELIA_PREVIEW_PORT` | `4010` | the port the preview server listens on |
| `ELIA_PREVIEW_WIDTH` | `1280` | viewport width |
| `ELIA_PREVIEW_HEIGHT` | `900` | viewport height |
| `ELIA_PREVIEW_WAIT` | `500` | milliseconds to settle after load |
| `ELIA_PREVIEW_TIMEOUT` | `10000` | milliseconds to wait for a page to load |
| `ELIA_PREVIEW_THEME` | *(browser default)* | colour scheme to emulate: `dark` or `light` |

`tmp/preview/` is gitignored, so a preview is never committed and never reaches
a deploy. `assets/node_modules` is gitignored too, so a worktree a chat made
for itself has none until the chat copies the live tree's in (DEPLOY-29);
without it `bin/preview` installs the workspace's own packages on the first run
(PREVIEW-14), which needs the network and takes a second or two. The Playwright
CLI is not among them — it is user-wide, installed once for the user
(BROWSER-2) — so a preview in a new worktree installs no browser and no CLI.

## Out of scope

- Previewing the deployed tree, and a preview of the user's real chats,
  projects and settings: a preview runs the test env app on its own data — the
  sample chat it seeds (PREVIEW-10 - PREVIEW-12, PREVIEW-15 to PREVIEW-18) and
  nothing else. A dev-env
  preview over a copy of the live data would be a separate change.
- Scripted interaction (clicking, hovering, typing, a streaming turn) and video
  or Playwright traces: a preview navigates and waits. The scripted turn of
  PREVIEW-15 runs server-side before the page is visited — it is not
  interaction with the page.
- Browsers other than Chromium, and sizing below the phone breakpoint.
- A preview tool of its own with an approval card: it runs through `shell`,
  whose `timeout_seconds` a long first run (npm, a compile, the browser) needs.

## Implementation

- `Elia.Preview` (naming, path safety, the URLs, the chat id a preview is given
  for its links, PREVIEW-5, the sample chat, the paused
  question of PREVIEW-15, the chat with a terminal running, PREVIEW-17, and the
  chat with sub-tasks, PREVIEW-18, no
  browser), `EliaWeb.PreviewController` + a router
  entry (PREVIEW-7), `test/elia_web/browser/preview_test.exs` with
  `use EliaWeb.BrowserCase` (PREVIEW-1 - PREVIEW-6, PREVIEW-10 - PREVIEW-12,
  PREVIEW-15, PREVIEW-17), `bin/preview` (PREVIEW-1, PREVIEW-14), the transcript's image
  styling in `EliaWeb.ChatLive` (PREVIEW-8), `AGENTS.md` and
  `docs/agents/harness.md` (PREVIEW-9).

## Tests

- `test/elia/preview_test.exs` (naming and path safety, PREVIEW-4, PREVIEW-7;
  the sample chat, PREVIEW-10 - PREVIEW-11; the paused question's id, path and
  input, PREVIEW-15; the chats seeded past the list's first page, PREVIEW-16;
  the chat with a terminal running, PREVIEW-17; the chat with sub-tasks and
  their ids and paths, PREVIEW-18; the chat whose jail is off, PREVIEW-19).
- `test/elia_web/browser/preview_test.exs` (a preview run itself: the paths it
  writes and its report, the theme and width it emulates, the sample chat as a
  saved chat, its own tag — PREVIEW-1 to PREVIEW-3, PREVIEW-5, PREVIEW-6,
  PREVIEW-12, PREVIEW-13).
- `test/elia_web/controllers/preview_controller_test.exs` (PREVIEW-7), against a
  throwaway live tree (`Elia.LiveTree.create/0`) with a chat's worktree under
  `tmp/worktrees/` and with none.
- `test/elia_web/live/chat_live_test.exs` (an image in a message, PREVIEW-8).
- `test/elia/skills_test.exs` (the preview instruction the agent follows names
  the dark, mobile default in `AGENTS.md`, PREVIEW-9).
- `bin/preview`'s install when `assets/node_modules` is missing (PREVIEW-14) is
  checked by hand, like the preview run itself, which needs a browser:
  `bin/preview`, from a chat in Elia's own project.
