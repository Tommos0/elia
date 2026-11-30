# Elia API

Status: Draft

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
  terminal (SKILL-14, PROJ-21).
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
- **EAPI-14** A chat the operator makes carries a marker in the task metadata the
  chat already has, so it is told apart from a chat the user began (STORE).
- ~~**EAPI-15** A chat the operator makes works in a worktree of its project
  rather than in the project's own folder, so an application running from that
  folder is not edited under it.~~ Removed: whether a chat works in a worktree is
  the project's own rule (DEPLOY-28), and the interface only names the project
  the chat belongs to.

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
a restart like any other. A chat the operator makes carries the marker of
EAPI-14 in the task metadata a chat already has; a chat saved before this change
carries none and reads as a chat the user began, so the change is backward
compatible and needs no migration.

## Implementation

- `lib/elia_web/controllers/elia_api_controller.ex` — the route, the token, the
  limit and the session (EAPI-1 to EAPI-4, EAPI-6)
- `lib/elia/api/tools.ex` — the operator's toolset (EAPI-5, EAPI-7 to EAPI-14)
- `lib/elia_web/router.ex` — the single route (EAPI-1)

## Tests

- No test: EAPI-1 to EAPI-14 — no code yet; this spec is drafted ahead of the
  implementation it names.
