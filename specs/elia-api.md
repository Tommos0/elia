# Elia API

Status: Implemented

Stem — a voice assistant on this machine — needs to operate Elia: start a chat
with a task, follow what it is doing, answer what it is waiting for, and stop it
again. The interface it is given is deliberately the smallest one that can
express that: a single route that takes text and answers text. Every operation
is a tool the operator session calls on Elia's own side, so no part of Elia's
object model — chats, calls, approvals — appears on the wire, and the interface
does not change when Elia gains an operation. The operator is a session with the
tools that manage chats and nothing else: it can run no command, read or write
no file and open no terminal, so what a caller reaches is exactly the
operations and never the machine. Nothing here is behaviour of its own — each
operation is the one its own spec already defines (SESS, APPR, ASK, DONE, STOP)
— and this spec is the door and the toolset.

## Requirements

- **EAPI-1** The interface is one route, `POST /api/elia`: the request's body is
  the caller's text and the response's body is the operator's reply text.
- **EAPI-2** A request without the configured token in the `x-elia-token`
  header, or one that is not that token, is refused with `401` and nothing runs.
- **EAPI-3** A request whose body is empty, and one longer than the configured
  limit, is refused with `422` and nothing runs.
- **EAPI-4** A request's text is appended to one long-lived operator session as a
  user message and a turn runs to its end; a later request continues that same
  session, so the operator may refer to what a caller said before.
- **EAPI-5** The operator session is started with the chat-management tools and
  no others: no tool that runs a command, reads or writes a file, or opens a
  terminal (SKILL-14, PROJ-21). Which chat is the operator's is what the settings
  hold (EAPI-4), so the session of *that* chat runs those tools and no others
  however it was started — by the route, by the user opening the chat, or by a
  chat resumed after a restart — and every other chat runs the ordinary
  registry, a chat the operator started included.
- **EAPI-6** A request that arrives while the operator's turn is still running is
  refused with `409` and changes nothing (SESS-3).
- **EAPI-7** The operator session's tools do not pause for an approval, so a turn
  ends in a reply rather than in a wait (APPR-8).
- **EAPI-8** A tool makes a chat in a named project with an initial task, and
  answers the chat's id; the chat belongs to that project and works in that
  project's folder (PROJ-9).
- **EAPI-9** A tool lists the chats of a project, and reads one chat's state: its
  status, its title and its last message.
- **EAPI-10** A chat's state names its open calls, each with its call id and
  whether it awaits an approval or an answer (SESS-34).
- **EAPI-11** A tool answers an open call by its id: an approval is approved or
  denied, and a call that awaits input is given an answer (ASK). A call id that
  is not open in that chat is refused and nothing changes.
- **EAPI-12** A tool sends a follow-up message to a chat that already exists
  (SESS-3).
- **EAPI-13** A tool stops a chat's running turn (SESS-8), and a tool marks a
  chat done (DONE-1).
- **EAPI-14** A chat the operator makes carries a marker of its own in what is
  saved about it, so it is told apart from a chat the user began; the marker is
  not in the task metadata a sub-task owns, and a chat that has none is read as
  a chat the user began (STORE).
- ~~**EAPI-15** A chat the operator makes works in a worktree of its project
  rather than in the project's own folder, so an application running from that
  folder is not edited under it.~~ Removed: whether a chat works in a worktree is
  the project's own rule (DEPLOY-28), and the interface only names the project
  the chat belongs to.
- **EAPI-17** A chat the operator made is an ordinary chat of the user's and not
  a sub-task: its page opens, the chat list marks it so the user tells it apart
  from a chat they began (EAPI-14), and marking it done writes no task result
  (UI-48).
- **EAPI-18** A tool that acts on a chat — sending to it, stopping it or marking
  it done — refuses the operator's own chat and changes nothing (EAPI-11,
  EAPI-13). A tool that only reads a chat's state, or answers a call in it, is
  not refused.
- **EAPI-19** The operator's instructions make a request a chat rather than
  work here, and keep its own acts to a few seconds: a request for work to be
  done is one `start_chat` with the request as its task, however quick it
  looks, and the reply names that chat's id and stops — the chat works on its
  own from the moment it starts, so the operator neither does the work itself
  nor waits for it. A caller that asks again later is asking how it is going,
  and is answered by reading the chat again: its status, its last message and
  the calls it waits on (EAPI-9, EAPI-10).
- **EAPI-20** The operator's instructions keep the reply to a few sentences —
  the chat's id and a line on what it is doing, or the state it is in — carrying
  nothing of the task's own words, the reasons or the detail, and they say that
  what a caller is answered with is cut at the bound of EAPI-21, so the chat's id
  comes first.
- **EAPI-21** What a caller is answered with is bounded, whatever the operator
  wrote: at most three sentences and at most 400 characters, with the `…` that
  marks a cut inside that count. A reply is cut at the end of the last sentence
  that fits; where no sentence ends within the bound, at the last whitespace
  before it; and at the bound itself where there is no whitespace — so a word is
  split only where there is nothing to cut at. A list marker such as `1.` is no
  sentence end, whether indented or not and whatever line ending it follows, and a
  marker's number is a short one, so a reply that opens `2024.` is a sentence. A
  reply already within the bound is answered as it is, and the operator's chat
  keeps the whole of what it wrote, which is where the rest of it is read
  (EAPI-4). Both doors cut it the same way (OPLOG-10).

## Terms

- **Caller** — the program on this machine that talks to the route: Stem.
- **Operator** — the session behind the route. An ordinary chat, with the tools
  that manage other chats.

## Configuration

- `:token` — the token EAPI-2 requires, stored in the settings database and
  shown on the settings page.
- `:max_text_bytes` — the limit of EAPI-3.
- `:operator_chat_id` — the chat id of EAPI-4's session, fixed, so the operator
  is the same conversation across a restart.

## Out of scope

- Streaming, SSE, or a push of any kind: a caller that wants to know how it is
  going asks again.
- A JSON schema, or any resource addressed in the path.
- More than one caller, and more than one operator session.
- Per-caller scoping, spend or identity: the caller is this machine's own user.
- The operator doing the work itself: it starts a chat, and a chat is where work
  happens.
- Whether that chat works in a worktree of its project: that is the project's own
  rule (DEPLOY-28), and the interface only names the project it belongs to.

## Stored data

The operator session is an ordinary saved chat (STORE), so its history outlives
a restart like any other. Which chat that is is what the settings hold (EAPI-4),
so a restart picks up the same one.

Two things are stored: the entry of EAPI-2, EAPI-3 and EAPI-4 in the settings
database (CONF-1), and the marker of EAPI-14 in a saved field of a chat's own
(STORE-56).

The settings entry is new, so an entry written before this change holds no
`token`, `max_text_bytes` or `operator_chat_id` at all — and neither does a
database that has never used the API. Each missing value is filled in the first
time it is asked for, in one update (CONF-29), and then kept: the token and the
operator's chat id are generated once and do not change on a later read, and the
limit falls back to its default. Nothing older has to be migrated, and a token
stored blank is stored blank: it refuses every caller rather than being replaced
with a new one (EAPI-2). Deleting the entry gives a new token and a new operator
chat, which refuses callers holding the old token.

The marker of EAPI-14 is a key of its own in a chat's saved record
(`api_marker`, STORE-56) and never the `task` a sub-task's metadata is written
in (STORE-16), whose shape is a `parent_id` and, once the task ends, a result —
a chat the operator started has neither.

A chat saved without the marker reads as a chat that is not the operator's,
which is what every chat the user began is, so nothing older changes; and a file
with no `api_marker` entry is the shape every chat saved before this change
already has, so no fixture in an older shape is needed. The one file that reads
differently is one that holds the marker in `task` — the shape an earlier
revision of this feature wrote while the marker rode there. It is read as a chat
the user began, because the marker is read from its own key and never from
`task`; the chat stays an ordinary chat of the user's either way, since
`load_task/1` is `nil` for it (its `task` map carries no `parent_id`, STORE-16),
so nothing nests it and no result is written to it.

The marker is read back when a session for the chat starts (STORE-56), so a
session that did not write it — the chat page's, the resumer's, one a follow-up
message starts — holds it too and its next save keeps it. A save that gives no
marker writes no entry, so a chat the user began carries none however often it
is saved.

## Implementation

- `lib/elia_web/controllers/elia_api_controller.ex` — the route of EAPI-1 to
  EAPI-3: the token, the body up to the limit and the refusals, answered as
  plain text. The turn itself is not here.
- `lib/elia/api/operator.ex` — the session behind the route (EAPI-4, EAPI-6):
  the request as a message in the operator's chat, the tools it may reach, and
  its wait for the reply. That wait has a ceiling of two minutes: a turn still
  running when it is reached answers `504` with words saying so, and the turn
  goes on, so the next request finds the operator busy (EAPI-6) rather than
  waiting behind it. The `/operator` page's own text input comes through the
  same turn (OPLOG-10), so both doors are one behaviour, and both cut what they
  answer with to the bound of EAPI-21 the same way. The operator's chat is
  saved by its own session on its first turn, as any chat of the app is; until
  then the settings page's link to it opens an empty chat.
- `lib/elia/api/tools.ex` — the operator's toolset (EAPI-5, EAPI-7 to EAPI-14,
  EAPI-18 to EAPI-21), a `Elia.Skill` the session is started with, and no other.
  Its instructions make a request a chat whose id the reply names, so the
  operator neither does the work here nor waits for it, keeps the reply to a few
  sentences rather than a report of the chat, and say that the bound of EAPI-21
  cuts what a caller is answered with, so the chat's id comes first (EAPI-20). A
  tool that acts on a chat answers with a refusal for the operator's own chat and
  changes nothing (EAPI-18); the tools that only read one, and the one that
  answers a call in it, are not refused.
- `lib/elia/api.ex` — the marker of EAPI-14 (STORE-56) and the toolset of
  EAPI-5 in one place, with EAPI-4's answer to "is this chat the operator's?"
  read from the settings and nothing else, so asking starts no session and
  writes nothing. It is the one place the marker's value is named: the store
  saves and reads the key, and `marked?/1` says whether a value read from it is
  the marker.
- `lib/elia/api/config.ex` — the token of EAPI-2, the limit of EAPI-3 and the
  operator's chat of EAPI-4, in one entry of the settings database (CONF-1)
- `lib/elia/agent/session.ex` — `put_operator_skills/1`, which puts the
  operator's tools in place for the chat the settings name, whichever way the
  session was started (EAPI-5). It runs at init, before a resume, so a resumed
  chat keeps them. The marker of EAPI-14 is read from the chat's own key when a
  session starts and written back with every save (STORE-56), so a chat the
  operator started keeps it however it is reached and however often it is used.
- `lib/elia/store.ex` — the marker's key (EAPI-14, STORE-56): `save/3` takes
  `api_marker:` and writes it only when it is given, and `load_api_marker/1`
  reads it back, or `nil` for a chat that has none. It is a key of the saved
  record like any other, read by the same cheap `load_meta/1` a listing's other
  per-chat values are read by (STORE-44, STORE-45).
- `lib/elia_web/router.ex` — the single route, on a pipeline of its own, since
  the `:api` pipeline's `plug :accepts, ["json"]` would refuse a text request
  (EAPI-1)
- `lib/elia_web/live/settings_live.ex` — the token and the limit on the settings
  page, where the user reads and sets them (EAPI-2, EAPI-3; CONF-25)
- `lib/elia_web/live/chat_live.ex` — a chat the operator started opens as the
  ordinary chat it is: the task header is drawn for a sub-task's metadata only,
  so opening that page is no `KeyError` (EAPI-17, UI-48).
- `lib/elia_web/chat_list.ex` and `lib/elia_web/chat_status.ex` — the mark a chat
  the operator started shows beside its status in the chat list, read from the
  marker of EAPI-14 and drawn the way the list marks a running terminal and a
  live worktree (EAPI-17). The list reads the chat's own key with
  `Elia.Api.marked?/1`, so it holds no copy of the marker's shape and a chat
  whose metadata is a sub-task's is not marked.

## Tests

- `test/elia/elia_api_test.exs` — the route and the toolset (EAPI-1 to EAPI-14,
  EAPI-17 to EAPI-21):
  a reply answered as text, a later request continuing the same session, the
  token and the empty and oversized body refusals, the busy refusal, the toolset
  that reaches nothing on the machine — for the operator's chat however its
  session was started, and the ordinary tools for every other chat — a tool call
  that needs approval answered without one, the tools that start, list, read,
  answer, message, stop and mark done a chat, an open call of each of the two
  kinds reported and then answered, the marker of a chat the operator made and
  that it survives a restart and a later use of the chat, a chat the user began
  and a sub-task reading as unmarked (EAPI-14), that marking such a chat done
  writes no task result (EAPI-17), the refusal of each tool that acts on the
  operator's own chat, with the two tools that only read a chat still reading it
  (EAPI-18), and the instructions that send a request to a chat and name that
  chat's id in the reply, a later ask being answered by reading the chat again
  (EAPI-19), the instructions that keep a reply to a few sentences, with the
  task's own words left out and the bound of EAPI-21 named so the chat's id comes
  first (EAPI-20), and that bound itself: a long reply cut at a sentence end and
  ending in `…`, a short one answered as it is, one with no sentence end within
  the bound cut at a space, a numbered list's `1.` no sentence end, the `…` inside
  the 400 characters, and the whole reply still in the operator's chat (EAPI-21).
- `test/elia_web/live/operator_live_test.exs` — the page's own text input
  answered with the bound as well, so both doors cut the same way (EAPI-21).
- `test/elia/store_test.exs` — the marker's own key (STORE-56): what a save
  writes, what `load_api_marker/1` reads back, and the `nil` it answers for a
  chat that has none.
- `test/elia_web/live/task_ui_test.exs` — the chat page of a chat the operator
  started: it opens, and no task header is drawn for it (EAPI-17).
- `test/elia_web/live/chat_list_test.exs` — the chat list's mark of a chat the
  operator started, and the absence of it on a chat the user began and on a
  sub-task (EAPI-17).
- `test/elia_web/live/settings_live_test.exs` — the token and the limit shown on
  the settings page and saved from it (EAPI-2, EAPI-3).
- `test/elia_web/browser/settings_sections_test.exs` — the Elia API section
  among the page's sections, in a real browser (CONF-25).
