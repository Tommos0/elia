# Operator log

Status: Implemented

The Elia API ([EAPI](elia-api.md)) is operated by another program on this
machine: requests arrive at `POST /api/elia`, each one a command for the
long-lived operator session, and each one answered in words. Nothing in the app
shows what has been asked or answered, so the only way to see it is the
operator's own chat or the server's log. `/operator` is a page in the UI for
exactly that: every request the route handled, with the text it carried and the
answer it got, newest first and live — and a text input of its own, so a command
can be given from the page without a caller.

The page is a window on the route, not a second door to the machine: what a
command given here reaches is what a request reaches, which is the operator's
chat-management tools and nothing else (EAPI-5).

## Requirements

- **OPLOG-1** `/operator` is a page listing the requests the operator's route
  handled, newest first, with a count of those shown.
- **OPLOG-2** An entry records the UTC time its request arrived, the text it
  carried, where it came from — a caller of the route, or the page's own input —
  and the answer it got: the status answered and the words answered.
- **OPLOG-3** An entry is written when the request arrives, before its turn
  ends, and its answer is filled in when the turn ends, so a request whose turn
  is still running shows in the log as one still running. A request the app
  answered before its turn ended — the `504` of a turn that outlasts the wait
  (EAPI-1, EAPI-7) — keeps that answer, and the reply the turn later gives stays
  in the operator's own chat, which is where the rest of it is read.
- **OPLOG-4** Every request the route handles writes an entry, a refusal (400,
  401, 409, 422, 503, 504) included, with the status and the words it was
  answered with; what a request carried in its `x-elia-token` header is never
  written into the log, and a request refused before its body was read carries
  no text.
- **OPLOG-5** An entry written and an answer filled in reach every open
  `/operator` page as they happen, without a reload.
- **OPLOG-6** The log keeps at most 200 entries, newest first; an entry past
  that drops the oldest.
- **OPLOG-7** The log outlives a restart and a deploy: each entry written and
  each answer filled in reaches the file as it happens, and the entries are read
  back when the app starts.
- **OPLOG-8** A log file that is missing, unreadable or not of the stored shape
  reads as an empty log, and neither a read nor a write of it raises; nor does a
  log the app cannot reach at all — its process not running, or one that takes
  longer than a call waits — fail the request whose entry it was to be.
- **OPLOG-9** A "Clear" button empties the log, in memory and on disk, and
  every open `/operator` page reflects it.
- **OPLOG-10** The page has a text input and a Send control: the text given is
  sent to the operator the way a request's text is — the same one long-lived
  session (EAPI-4), and the same limit with the same refusal for a text that is
  empty or longer than it (EAPI-3) — and it appears in the log as an entry like
  any other, marked as coming from the page.
- **OPLOG-11** A text given while the operator's turn is still running is
  refused with the words and status a request gets (EAPI-6), and nothing runs.
- **OPLOG-12** A command given from the page needs no token of its own: it is
  Elia's own UI, not a caller (OPLOG-4).
- **OPLOG-13** The Elia API section of the settings page links to `/operator`.
- **OPLOG-14** An entry an app restart read back without an answer keeps showing
  as one still running, and `/operator` renders it as it renders any other
  entry.

## Out of scope

- Access control on `/operator`: like Sessions and the Logs page, anyone who can
  reach the app sees it. Its socket is bound to this server's own origin
  (SOCK), which bounds the page, not the person.
- Filtering, searching or downloading the log, and marking an entry by hand.
- Restarting the operator session, or editing what a request said.
- Recording anything a caller's request did not carry: no header other than what
  OPLOG-4 refuses to write, no caller identity, no more than one caller.

## Stored data

The log is one file, `.elia/operator_log.term`, holding a list of entry maps,
newest first: each with `at` (a `DateTime`, UTC), `text` (a string), `source`
(the atom `:api` or `:page`), `status` (a whole number, absent while the turn is
still running) and `reply` (a string, written with the status). An entry read
back without `status` and `reply` — a request whose turn was still running when
the app stopped — carries them as absent again, which the page shows as one
still running rather than raising on (OPLOG-3, OPLOG-14). It is an Erlang term
rather than JSON, like the saved chats (STORE-1), and a write renames a new file
into place as a save does, so a log is never left half written (STORE-2).

The file is new, so there is nothing older to migrate: a deployment that has
never used this feature has no such file, and it reads as an empty log
(OPLOG-8). A file that is not of the shape above — one written by hand, or a
shape an older version wrote — is read as an empty log rather than raised on, so
a bad file costs the log and nothing else. `.elia/` is git-ignored (STORE-8),
so the file is never committed, and a jailed command sees no part of it.

## Implementation

- `lib/elia/operator_log.ex` — the entries, the cap and the file: a process
  holding the log, `record/1` for a request's arrival, `answer/2` for the turn's
  end, `clear/0`, and a `Elia.PubSub` topic the page follows (OPLOG-3,
  OPLOG-5 to OPLOG-9).
- `lib/elia_web/router.ex` — the `/operator` route (OPLOG-1).
- `lib/elia_web/live/operator_live.ex` — the page: the list, its count, the
  Clear button and the text input with its Send control (OPLOG-1, OPLOG-9 to
  OPLOG-12).
- `lib/elia/api/operator.ex` — the operator's turn, which both doors go through,
  each with its entry written before it and answered after (OPLOG-3, OPLOG-10 to
  OPLOG-12): the route EAPI-1 to EAPI-7 already describe, and the page's own
  input. EAPI-3's words for a text that is empty or too long live here with it,
  so both doors refuse in the same words (OPLOG-10).
- `lib/elia_web/controllers/elia_api_controller.ex` — an entry for a request the
  route refuses before any turn ran, and the turn's own entry through the module
  above (OPLOG-3, OPLOG-4).
- `lib/elia_web/live/settings_live.ex` — the link to the page from the Elia API
  section (OPLOG-13).

## Tests

- `test/elia/operator_log_test.exs` — the entries, the answer of a turn, the
  cap, the file written and read back, one read back without an answer, a file
  that is not of the shape, a write that cannot be made, and clearing (OPLOG-2
  to OPLOG-9, OPLOG-14).
- `test/elia/elia_api_test.exs` — a request that writes an entry for each of the
  refusals and for a turn's answer, and no token in any entry (OPLOG-3,
  OPLOG-4). The `504` of a turn that outlasts the two-minute wait is not tested:
  the wait is a constant, so reaching it would take a test two minutes.
- `test/elia_web/live/operator_live_test.exs` — the page, its count, an entry
  written and answered live, one read back without an answer, clearing it, and
  the text input sending a command (OPLOG-1, OPLOG-5, OPLOG-9 to OPLOG-12,
  OPLOG-14).
- `test/elia_web/live/settings_live_test.exs` — the link to `/operator` from
  the Elia API section (OPLOG-13).
