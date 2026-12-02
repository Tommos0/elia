# Client sessions

Status: Implemented

A Sessions page lists every browser tab that currently has Elia open, with
details about each one: IP address, browser, operating system, the page it's
on and how long it has been connected. It answers the question "who has
Elia open right now?"

"Client session" here means one connected tab. It is unrelated to agent
sessions ([Agent sessions](agent-sessions.md)), which are conversations.

## Requirements

### Tracking

- **CLIENT-1** Every connected LiveView page is tracked as a client session
  for as long as its connection is open. When the tab closes or disconnects,
  the session disappears. Requests that don't connect (the static first
  render) aren't tracked.
- **CLIENT-2** Each client session records:
  - a random id;
  - the IP address of the client, formatted as IPv4 or IPv6;
  - the raw `User-Agent` header (empty if missing);
  - when it connected (UTC);
  - the path it's on.
- **CLIENT-3** When a tab changes URL inside the same LiveView (a live
  patch), its path is updated. Navigating to another LiveView ends the old
  session and starts a new one.
- **CLIENT-4** Tracking works across nodes (Phoenix Presence over
  `Elia.PubSub`).
- **CLIENT-10** The recorded IP is the real client IP even behind a reverse
  proxy. If the request carries an `X-Forwarded-For` header (set by e.g. a
  Cloudflare Zero Trust tunnel), the first (client) address in it is used;
  otherwise the socket peer is used.

### Sessions page

- **CLIENT-5** `/sessions` lists all client sessions, newest first, with
  a count. The page's own tab is included and marked "This tab".
- **CLIENT-6** Each row shows the browser and OS summary, the full user
  agent, the IP address, the page (a link to it; chats show their title,
  see STORE-7) and how long ago it connected.
- **CLIENT-7** The list updates live as tabs connect, disconnect or change
  page, without a reload.
- **CLIENT-8** The browser and OS summary is derived from the user agent:
  - browsers, checked in this order: Edge (`Edg/`), Opera (`OPR/`), Firefox,
    Chrome, Safari;
  - operating systems, checked in this order: Windows, iOS (`iPhone`/`iPad`),
    Android, macOS, Linux.

  Browsers show their major version when the user agent includes one. OS
  versions aren't shown: browsers freeze them (macOS always reports 10.15.7,
  Windows 11 reports 10). iOS and Android count as mobile. Unrecognised
  values show as "Unknown browser" and "Unknown OS".
- ~~**CLIENT-9** The app header has a "Sessions" link to `/sessions`.~~
  Retired: the header keeps no Sessions control; the page is reached from the
  settings page's "Sessions and system" section (`#sessions-link`, CONF-42).

## Out of scope

- A history of closed sessions.
- Grouping tabs by browser or cookie session.
- Disconnecting or blocking a session.
- Access control. Elia has no authentication, so anyone who can reach the
  app can see this page and the IP addresses on it. Proxy headers are trusted
  as-is (Elia doesn't run behind an untrusted proxy); a client that can
  connect directly could spoof `X-Forwarded-For`, so the shown IP is
  best-effort. What this page's socket does bound is the page it comes from:
  the handshake must name this server's own origin ([SOCK](socket-origin.md)),
  which says a page came from here, not who is using it.

## Implementation

`EliaWeb.Presence`, `EliaWeb.ClientTracker` (an `on_mount` hook on all
LiveViews), `EliaWeb.UserAgent`, `EliaWeb.SessionsLive`.

## Tests

- `test/elia_web/live/sessions_live_test.exs` (the tracked page and what it
  records, the list and its rows, the live updates — CLIENT-1 to CLIENT-3,
  CLIENT-5 to CLIENT-7, CLIENT-10).
- `test/elia_web/user_agent_test.exs` (the browser and OS summary, CLIENT-8).
- No test: CLIENT-4 — tracking across nodes needs more than one node, and the
  suite runs none.
