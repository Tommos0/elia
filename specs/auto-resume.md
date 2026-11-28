# Auto resume

Status: Implemented

A turn runs in the chat's session process (SESS-1), and a restart kills it: the
session and the turn's task are gone, the chat is left with the messages the
turn had saved, and its record still holds a `turn` (INTR-1). [Interrupted
turns](interrupted-turns.md) makes that visible — the chat is listed as
interrupted, its transcript says the app restarted (INTR-2, INTR-3), and the
user carries on by sending a message. That is the right answer when the server
came back from a crash, and the wrong one for the restart Elia asks for itself:
a "Restart" deploy (DEPLOY-7) stops every running turn to load new code, and the
work those chats had in flight is what the user wants back when the server comes
up, not a note telling them to carry on.

This feature resumes them: when the application starts, the chats a restart cut
a turn short in carry on by themselves, from the history the chat already holds.
A resumed turn is the same turn, run by a new session — the tool results the turn
had already written stay, and the tool calls the restart cut off are closed with
an error result exactly as INTR-3 closes them (SESS-21), so the model is told
what happened and nothing is handed back to it as if it had finished.

A sub-task chat is resumed like any other (RESUME-7), and nothing has to be put
back first: a child is a child because its saved chat says so (STORE-16,
STORE-17), not because anything in memory holds it, so the parent's
`await_task` on it still waits (SUBTASK-27) and its chat being marked done is
still what ends its task (SUBTASK-20, SUBTASK-33).

Resuming runs a model and its tools with nobody watching, which bounds the
feature. One automatic resume follows a turn's interruption and never a second
one (RESUME-5): a resume whose own work takes the server down therefore ends as
a note in the transcript rather than as a restart loop (RESTART-1, RESTART-4),
and the user's next message — the recovery interrupted turns always had — is
still how such a chat carries on. A chat that was waiting for the user is not
resumed either, and it is not left with a note telling it to carry on: the turn
comes back waiting for them — the calls it was waiting on are put to them again
(RESUME-9) and a turn that had paused at a limit is paused still (RESUME-10) —
and what they decide is what the turn then does (RESUME-11). A restart cannot
answer for the user, so the wait is the one thing it carries across.

## Requirements

- **RESUME-1** When the application starts, `Elia.Agent.Resumer` — a child of the
  application's supervisor (`Elia.Application.children/0`, HOT-10) — starts a
  session (`Elia.Agent.ensure_started/2`, SESS-1) for every saved chat a restart
  cut a turn short in (INTR-2, STORE-31, STORE-39). The scan reads every saved
  chat and not the chat list's first page (STORE-39), a sub-task chat's session
  is started before the session of the chat that started it (STORE-18), a chat
  whose session is already running is left to that session (`Elia.Agent.live?/1`,
  SESS-32), a chat whose session fails to start is logged and left out of the
  rest of the scan, and the scan never holds up the application's own start: it
  runs in the resumer's own process, after its own child has started.

- **RESUME-2** The decision is the session's, not the boot scan's: a session
  starting for a chat whose saved record holds a `turn` (STORE-30, INTR-2)
  resumes that turn (RESUME-3) instead of only announcing it, unless RESUME-5 to
  RESUME-10 say otherwise — the record saying the turn was already resumed,
  automatic resume being switched off, the turn having been paused at a limit
  (RESUME-10), or its step having been waiting for the user (RESUME-9). A page
  opening a chat and a boot scan that got there first therefore do the same
  thing: which of them started the session makes no difference.

- **RESUME-3** A resumed turn carries on from the history the chat already
  holds, with no new user message: the session closes the tool calls the restart
  left unanswered (SESS-21) and appends one harness message (UI-9) — "The app
  restarted while this turn was running. Carrying on with it." — marked as
  INTR-3's notice is, so the transcript shows it as an error row (UI-73) that
  stays afterwards. It is saved as INTR-3 saves its notice, and the loop then
  runs over the chat's history as it does for a turn a message starts (SESS-3,
  COMPACT-5), with the chat's own model selection (MODEL-3), turn limits
  (SESS-31), jail setting (SESS-30), reasoning effort (SESS-40), project and
  compaction state (COMPACT-24).

- **RESUME-4** A resumed turn is a turn like any other, and its chat says so: the
  chat's status is `:running` from the moment the session starts (SESS-4,
  SESS-19), so it is listed as `working` (UI-59) in place of `interrupted`
  (INTR-2, UI-72) in every page, whether or not it shows that chat; its tool
  calls are put to the user for approval as a turn's are (APPR-2); the user can
  stop it (SESS-8); and it reaches a limit, pauses or ends as a turn does
  (LOOP-19, STOP-1).

- **RESUME-5** The record of a turn an automatic resume started says so
  (`resumed: true`, STORE-30), and a chat whose record says so is never resumed
  again: a restart that cuts a resumed turn short leaves the chat interrupted and
  a session starting for it writes INTR-3's notice, so one automatic resume can
  never follow another, whatever the restart was — a resume whose own work takes
  the server down cannot become a restart loop (RESTART-1, RESTART-4). A turn
  the user sends afterwards (SESS-3) is an ordinary turn, and the next restart
  resumes it.

- **RESUME-6** Automatic resume is on unless it is switched off
  (`config :elia, Elia.Agent.Resumer, enabled: false`, read at boot). Switched
  off, no session is started for an interrupted chat at boot (RESUME-1) and a
  session starting for one writes INTR-3's notice instead of resuming it
  (RESUME-2, RESUME-3): a chat a restart cut short is then exactly what INTR-2
  and INTR-3 describe — except a turn that was waiting for the user, which comes
  back waiting for them whatever this is (RESUME-9, RESUME-10), since nothing of
  it runs by itself.

- **RESUME-7** A sub-task chat (SUBTASK-1) is resumed like any other, and
  nothing has to be put back first: a child is a child because its saved chat
  says so (STORE-16, STORE-17), not because anything in memory holds it. A
  parent's `await_task` on it still waits (SUBTASK-27) until its chat is marked
  done (SUBTASK-33) — the end that computes and saves the result (SUBTASK-9,
  SUBTASK-13). There is no watcher to put back (the retired SUBTASK-28) and no
  entry to take again (the retired SUBTASK-11): what waits for a child is the
  parent's own `await_task` call, and what makes it a child is its chat.

- **RESUME-8** A chat whose turn had paused at a limit when the restart came
  (SESS-27, LOOP-19) is not resumed: it was waiting for the user's decision, and
  its history still ends with the pause's own message (LIMIT-10). A session
  starting for it comes back paused instead, with the message and the decision
  the turn had (RESUME-10), and nothing carries the turn on without the user.

- **RESUME-9** A turn whose step was waiting for the user when the restart came —
  an approval (APPR-3) or an answer (ASK-3) it had put to them — is not resumed
  and is not closed with INTR-3's notice either: a session starting for the chat
  puts those calls to the user again, in the state they were in, and the turn is
  `:awaiting_approval` or `:awaiting_input` (SESS-4) as it was. What the user
  decides — each call approved or denied (APPR-4, APPR-6), each question answered
  (ASK-4) — is what the turn then does (RESUME-11), and no model call and no tool
  runs before they decide. A chat saved before this feature carries no such
  record, so its calls are the ones SESS-21 closes, and so is a call the app
  stopped in the middle of: it was running, not waiting.

- **RESUME-10** A turn that had paused at a limit when the restart came
  (SESS-27, LOOP-19) comes back paused: the session's status is `:paused`, its
  `snapshot/1` carries the pause's message and the page shows the banner and the
  two buttons of UI-57 as it did before the restart, and its next message starts
  a new turn as it did (RESUME-8). `Elia.Agent.resume/1` and
  `Elia.Agent.fail_task/1` (SESS-27) work as they do on a pause that was never
  interrupted: continuing carries the turn on from the history the chat holds,
  with the step count, the wall-clock budget and the token total started over
  (LOOP-19), and failing ends it with the limit's error (SESS-11, STOP-1) — the
  same two answers, from the same pause, and the pause is not asked again.

- **RESUME-11** What the user decides after a restart is the turn's own work: a
  decision or an answer they give releases the turn (LOOP-21, APPR-5, ASK-6) and
  it goes on in the same step sequence, over the history the chat already holds,
  with no new user message and no INTR-3 notice (RESUME-3, RESUME-9), and the
  results of the calls they decided on are the results of the calls the restart
  cut off. Continuing a turn that came back paused (RESUME-10) carries it on the
  same way. It is an ordinary turn from there — it says so in its chat (RESUME-4)
  and reaches a limit, pauses or ends as one does (LOOP-19, STOP-1) — and a
  restart that cuts it short leaves it a waiting turn again (RESUME-9,
  RESUME-10), since RESUME-5's one-resume rule is about a turn an automatic
  resume started.

## Configuration

`config :elia, Elia.Agent.Resumer, enabled: false` switches automatic resume off
(RESUME-6); anything else, including no configuration at all, leaves it on. The
test environment sets it to `false`, so a test run's own boot resumes nothing —
the tests that cover a resume turn it on for themselves (RESUME-2 to RESUME-5,
RESUME-7, RESUME-8) and drive the boot scan directly (RESUME-1, RESUME-6).

## Stored data

The `turn` record a chat carries while a turn runs (STORE-30) gains one optional
key, `resumed: true`, written for a turn an automatic resume started (RESUME-5).
This is backward compatible and needs no migration: a chat saved before this
change has no such key and is read as a turn that was not resumed, and the key
is dropped with the record as soon as the turn ends (INTR-1).

The same record gains a second optional key, `awaiting: true`, written while the
turn's step waits for the user — an approval (APPR-3) or an answer (ASK-3) — and
cleared when the last of them arrives (APPR-5, ASK-6) or the turn ends (INTR-1).
It is what tells a call the turn was waiting for the user with from one that was
running when the app stopped, so a session starting for the chat puts the first
kind to them again and closes the second (RESUME-9). It is backward compatible
and needs no migration: a chat saved before this change has no such key, so its
calls are the ones SESS-21 closes.

## Out of scope

- A manual resume control — a button on a chat, or one that resumes every
  interrupted chat — and a warning before a restart deploy that chats are
  running (CONF-19): a chat that isn't resumed carries on with a message, as
  INTR-3 says.
- Restoring what the restart took with the turn's process: a tool call the turn
  had issued and was running when the app stopped is closed as a failure
  (SESS-21), with no retry and no partial result kept. A call the turn was
  waiting for the user with, and a turn paused at a limit, are not restored this
  way: they come back with the turn and the user's own decision (RESUME-9,
  RESUME-10).
- Reconnecting a parent's own wait: the `await_task` call the restart killed is
  closed as any open tool call is (SESS-21, SUBTASK-20) and the parent's resumed
  turn asks again if it wants to wait (SUBTASK-27) — the child's own chat being
  marked done is what the wait then rests on (RESUME-7, SUBTASK-33).
- Carrying a turn's step count, time budget or token spend over the restart: a
  resumed turn is a new turn and its limits start afresh (RESUME-4, LIMIT-3,
  LOOP-19).

## Implementation

`Elia.Agent.Resumer` (the boot scan), `Elia.Agent.Session` (the record it
reads, the resume, the notice, the pending calls it rebuilds and the pause it
restores, RESUME-9, RESUME-10, RESUME-11), `Elia.Agent.Loop` (the turn a
decision releases, RESUME-11), `Elia.Application.children/0` (the resumer),
`Elia.Store` (`interrupted/0`, STORE-39; the `turn` record's `awaiting` key,
STORE-30).

## Tests

`test/elia/auto_resume_test.exs` (the boot scan and what it leaves alone,
RESUME-1, RESUME-6; a resumed turn, its notice and its record, RESUME-2 to
RESUME-5; a turn that was waiting for the user, RESUME-9, and what the user then
decides, RESUME-11; a chat whose turn was paused at a limit, RESUME-8, and the
two decisions that release it, RESUME-10; a sub-task chat resumed, and its
result collected by a parent's `await_task` after its chat is marked done,
RESUME-7), `test/elia/agent_test.exs` (the notice for a turn whose last message
was a tool call, INTR-3, SESS-21), `test/elia/store_test.exs` (STORE-39, and the
`resumed` and `awaiting` keys a turn's record carries, STORE-30),
`test/elia/tasks_test.exs` (a child resumed after a restart is still its
parent's child and a parent's `await_task` on it still waits, RESUME-7),
`test/elia_web/live/chat_live_test.exs` (the banner a turn that came back paused
shows on first render, UI-57, RESUME-10).
