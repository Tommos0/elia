# Chat forks

Status: Implemented

A conversation sometimes has to go another way from a point in the middle of it,
and today the only way is to open a new chat and let the agent re-derive the
context. A fork is a new saved chat holding a copy of the conversation up to a
chosen message: the control sits on the message in the transcript, the original
chat is untouched, and the fork is an ordinary chat — open, in the same project,
with the original's per-chat settings and a title that says it is a fork. A fork
taken at a user message puts that message's text in the new chat's box, so
editing it and sending it again is one step.

A message's text reaches the new chat's box through the box's own draft, which
is the browser's (UI-89): the server hands the text over with the navigation it
is already doing, and the browser writes it where the new chat's box reads it.
Nothing of it reaches a saved chat, so a fork is an ordinary saved chat and the
store's shape does not change.

## Requirements

### The control

- **FORK-1** A user message and an assistant reply in the transcript each carry a
  control that forks the chat at that message, and a tool call carries none.

### What a fork is

- **FORK-2** A fork is a new saved chat holding a copy of the original's messages
  up to the chosen one, and the original's messages, title and done flag are
  unchanged.
- **FORK-3** A fork taken at a user message copies the messages before it and
  puts that message's text in the new chat's message box; a fork taken at an
  assistant reply copies the messages up to and including it and leaves the box
  empty.
- **FORK-4** A fork holds the original's per-chat settings — its model, its
  reasoning effort, its jail, its auto-approved tools, its network setting and
  its turn limits — and belongs to the original's project.
- **FORK-5** A fork starts in its workspace root with no working directory of its
  own (WD-1, STORE-46).
- **FORK-6** A fork is an open chat (DONE-1) with no sub-task metadata
  (STORE-16), no terminal session (TERM) and no worktree (WTREE-3).
- **FORK-7** A fork's title is the original's title with a mark saying it is a
  fork, shaped as a title is (TITLE-2), so the chat list tells the two apart.
- **FORK-8** Choosing the control opens the fork.
- **FORK-9** No chat is saved and the chat is unchanged when the message chosen
  is not one a chat forks at or names no message of the chat, and the page says
  why. A message no chat forks at is a tool call, an assistant message with no
  text of its own — one that is only tool calls, the card the transcript draws
  (FORK-1) — and a note the harness wrote (UI-73), which is no part of the
  conversation the user had.

## Out of scope

- Forking a chat of another project into this one: a fork belongs to its
  original's project (FORK-4).
- A link between a fork and its original after the fork exists, in either
  direction, and merging a fork back.
- Forking a chat into a sub-task (SUBTASK), and a fork of a chat being anything
  but an ordinary chat.
- Forking at a tool call, and at a point inside a message rather than at the
  message.

## Stored data

Backward compatible, and no new field: a fork is an ordinary saved chat (FORK-2)
holding a copy of another chat's messages, so a version that knows nothing of
forks reads it as it reads any chat, and every chat saved before this change is
read as before.

## Implementation

- `Elia.Fork` (FORK-2 to FORK-7, FORK-9): the copy, taken from the original
  chat's session snapshot, so the history is the one the chat is showing rather
  than the one its file last held — messages whole, so a reply that called a
  tool and never got its result takes that call with it, and the existing
  handling of an unanswered call (SESS-21) closes it when the fork is opened; the settings and the title; and the new
  chat's file, written before the chat is opened, so its session loads those
  settings from it (SESS-41).
- `EliaWeb.ChatLive` (FORK-1, FORK-3, FORK-8, FORK-9): the control in the line a
  message already has under it, the `fork` event, the flash that says why a
  message cannot be forked at, and the navigation to the fork — with the chosen
  message's text pushed to the client first (FORK-3), which the composer's hook
  writes to the new chat's own draft before the page follows it (UI-89).

## Tests

`test/elia/fork_test.exs` (FORK-2 to FORK-7, FORK-9) is the fork itself: what it
holds, what it inherits and what it refuses. `test/elia_web/live/chat_fork_test.exs`
(FORK-1, FORK-8) is the control on a message and the chat choosing it opens, and
`test/elia_web/browser/chat_browser_test.exs` (FORK-3) is the message's text in
the new chat's box, which is the browser's own (UI-89) and so takes a real one.
