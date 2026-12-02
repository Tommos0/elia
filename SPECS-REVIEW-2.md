# Spec corpus review, second pass

Scope: the 73 specs in `specs/` (plus `README.md` and `plans/subagents.md`), read against SPEC
(`specs/spec-hygiene.md`) and TRACE (`specs/test-traceability.md`), and checked against `lib/` and
`test/` where a finding depends on them. Each finding is ordered by severity within its section,
and the sections are ordered by severity too. "→" marks the suggested change. Counts come from a
script that parses every `- **ID**` entry and its continuation lines.

## 0. The first review's findings, re-checked

| Finding | State now | Evidence |
| --- | --- | --- |
| C1 `cd` into protected paths | **Fixed** | WD-5 (`working-directory.md:33-40`) refuses protected paths while jailed; the Out-of-scope bullet is gone |
| C2 DEPLOY-5 order | **Fixed** | `deployment.md:139-146` merges, fetches deps, then tests |
| C3 forwarded-header origin rules | **Open** | RECOVER-13 `recovery.md:57-65` and SERVE-5 `preview-host.md:36-39` trust `X-Forwarded-*`; `socket-origin.md:67-70` refuses to |
| C4 DEPLOY-10 retirement note | **Fixed** | `deployment.md:477-482` now points at WTREE-5/6/7/9 |
| C5 RESUME index row | **Fixed** in the row, **but the same stale text is still in INTR-4** (see N2) | `interrupted-turns.md:56-57` |
| C6 reservation release | **Mostly fixed** | SPEC-22 (`spec-hygiene.md:56-61`) now releases by `rmdir`; `README.md:13` and the Out-of-scope bullet still say otherwise (see N7) |
| C7 "always" vs auto-approved | **Fixed** | APPR-16 `tool-approval.md:109-112`, SHELL-1 `shell-tool.md:18` |
| G1 spawns outside `Elia.Shell` | **Open** | `lib/elia/projects.ex:508,521` and `lib/elia/worktrees.ex:260` still `System.cmd` git |
| G2 ISOL-1 migration sentence | **Fixed** | `command-isolation.md:24-30` |
| G3 Tests-section-only coverage | **Open**, 13 of 14 left | see T1 |
| G4 Stored data sections | **Fixed** for the nine named; others remain (see N8) | |
| G5 DASH-9 chat count | **Fixed** | `dashboard.md:113-115` |
| G6 uploads in other projects | **Open** | `file-uploads.md:14` still speaks only for Elia's own tree |
| S1 history in requirements | **Partly fixed**: no `*Changed:*` notes remain; ~40 history-phrased requirements do (see S1 below) | |
| S2 "today" anchors | **Open** for VISION-4, ISOL-12, SUITE-6, VERIFY-8, VERIFY-9 | see S1 |
| S3 oversized requirements | **Open**: 57 live requirements over 150 words | see S2 |
| S4 module names in behaviour | **Open** in substance | not re-counted |
| S5 `:extension` vs `:core` | **Open** | `lib/elia/skills.ex:204`, `lib/elia/explorer.ex:301` accept both; WS-1 `workspace-policy.md:25-38` decides nothing by the split |
| S6 wrong cross-refs | **Partly open**: SUBTASK-1, WTREE-6 and DEPLOY-6 fixed; DEPLOY-8 still cites GUARD-8 (`deployment.md:280`), PRIO-2 still cites ISOL-7 (`process-priority.md:32`) | |
| D1-D4 duplication | **All open** | see D section |
| Stale module names | **Fixed** in live text; every remaining unknown name is in a struck-through entry, an `Implementation` "Removed:" list, a test-support module, or a process name | |
| `LOCAL-30` in `lib/` | **Fixed** | no `lib/` comment cites an undefined ID |

## 1. Contradictions

**N1. A turn that was waiting for the user is resumed after a restart, though the spec says it is not.**
The auto-resume intro says "A chat that was waiting for the user is not resumed either"
(`auto-resume.md:33-34`), and the index row says "never when it was waiting on the user"
(`README.md:140`). The requirements only exempt a turn paused at a limit (RESUME-8, `:102`). The
code does the same: `resumable?/1` checks only `paused?` (`lib/elia/agent/session.ex:1673`). So a
turn that was awaiting an approval or an `ask_user` answer when the server restarted is resumed.
SESS-21 closes its pending calls with "The app restarted while this tool was running."
(`agent-sessions.md:165-169`; `user-input.md:75-76` says the same for a question), and the model
then carries on with nobody watching. That message is false for a call that never ran, and the
user's pending decision is silently dropped.
→ Decide. If such turns should wait: add RESUME-n, "a turn whose last step holds a call awaiting
approval (APPR-2) or an answer (ASK-2) is not resumed; a session starting for it writes INTR-3's
notice", and fix `resumable?/1`. If they should resume: narrow the intro and the index row to
"never when it was paused at a limit", and give SESS-21 a separate result text for a call that
was awaiting the user rather than running.

**N2. Three live requirements still need the parent's task card that UI-43 and UI-44 removed.**
UI-43 (`chat-ui.md:727-734`) says nothing but the call is drawn on a `spawn_task`, and UI-44
(`:735`) is retired: "there is no task card". But:
- UI-58 (`chat-ui.md:792-796`): "The parent's task card says the child is paused
  (`#task-paused-<call_id>`)". No `task-paused` id exists in `lib/` or `test/`.
- ASK-9 (`user-input.md:52-54`): "the parent's task card (UI-44) and the sidebar (UI-47) say the
  child is waiting".
- INTR-4 (`interrupted-turns.md:53-57`): "which is what its parent's card shows (UI-44, UI-72) …
  its entry in the registry of running children is taken again (RESUME-7)". The registry is
  retired too (SUBTASK-11; RESUME-7 says nothing is put back).
→ UI-58: "The sidebar shows a paused chat …" and drop the card clause. ASK-9: "… and its own row
in every chat list says it is waiting (UI-76)". INTR-4: end the sentence after "like any chat
(STORE-31, SUBTASK-20)", then add "unless it is resumed (RESUME-7), when it is `working` again".

**N3. Origin trust behind a proxy (old C3, still open).** RECOVER-13 and SERVE-5 build the origin
from `X-Forwarded-Proto` and `X-Forwarded-Host`. SOCK's Out of scope (`socket-origin.md:67-70`)
refuses to read those headers. So behind a TLS proxy `/recover` accepts a POST while the socket
refuses the page. Without a proxy, a client can forge the headers to pass RECOVER-13.
→ Write one rule in SOCK, "an origin is same-site when …", that RECOVER-13 and SERVE-5 cite. Pick
either "forwarded headers are read only when `config :elia, :trusted_proxies` names the peer", or
"the configured `ELIA_ALLOWED_ORIGINS` (SOCK-4) decides everywhere".

**N4. ISOL-32 and ISOL-33 disagree on a `jail: false` call in a chat that is already unjailed.**
ISOL-32 (`command-isolation.md:304-307`) says such a call is *always* put to the user. ISOL-33
(`:308-311`) adds the notice only "where the chat's setting would otherwise have jailed it".
ISOL-19 (`:280-285`) says turning the jail off changes no approval. So in a chat whose jail is
off, the same command prompts with `jail: false` and runs auto-approved without it, and the
prompt's "runs unjailed" label (UI-101) says nothing a plain call wouldn't.
→ ISOL-32: "… is put to the user when it loosens anything: the chat's jail is on (ISOL-16,
ISOL-20)". Otherwise it is an ordinary call. Keep a test for each branch.

## 2. Gaps

**G1. Host-side git outside the single spawn point (old G1, still open), and PRIO-2 names a private function.**
ISOL-1 (`command-isolation.md:24-30`) says every process Elia runs goes through `Elia.Shell.run/2`.
PRIO-2 (`process-priority.md:27-33`) names `Elia.Shell.execute/3` as "the single spawn point",
but that function is a `defp` (`lib/elia/shell.ex:263`). PRIO-2 also cites the retired ISOL-7 for
"a compile a chat's own command runs". Meanwhile the WTREE sweep (`lib/elia/worktrees.ex:260`)
and project creation (`lib/elia/projects.ex:508,521`) call `System.cmd("git", …)` directly:
unjailed, not niced, no timeout.
→ Route both through `Elia.Shell.run/2` with `jail: false`, as DEPLOY-42 does for a push. Or add
one requirement listing the host-side git calls that are exempt, and why. In PRIO-2, say
"`Elia.Shell.run/2`" and drop ISOL-7.

**G2. A stale sentence in user-input's Out of scope describes a retired sub-task result.**
`user-input.md:77-78` says "the sub-task brief, which still tells a child to prefer noting a
question in its `questions` result (SUBTASK-1)". SUBTASK-3 is retired precisely because there is
no `questions` field (`subtasks.md:57-67`), and SUBTASK-9's result is `{"task_id", "summary"}`.
→ Delete the bullet, or replace it with "a child's question goes into its last message or to
`ask_user` in its own chat (SUBTASK-9, ASK-9)".

**G3. `reload_skills` and `update_ledger` have no approval citation.** In the APPR-7 table
(`tool-approval.md:44`), they are the only rows with no requirement behind "never". Every other
row cites one.
→ Cite SKILL-6 and COMPACT-22 (or whichever COMPACT ID defines the tool).

**G4. Uploads outside Elia's own tree (old G6).** Unchanged: `file-uploads.md:14`.
→ Add UPLOAD-n saying whether `<project>/uploads/` is meant to be committable in other projects,
or ignored.

## 3. Status honesty

No spec is `Draft` or `Planned`, and the five `Retired` specs have no live requirement. The
honesty problems are inside `Implemented` specs:
- **UI-58** has an unimplemented half (N2). It is the one live requirement found whose observable
  id is in neither `lib/` nor `test/`.
- **Live requirements citing retired ones: 29 citations of 19 retired IDs.** For example:
  SHELL-8 cited by ISOL-21, NET-27, PRIO-8, SHELL-10 and SHELL-15; UI-44 by ASK-9, INTR-4, SESS-19
  and UI-43; GUARD-1/6/8/9/13 by DEPLOY-8 and DEPLOY-11; SUBTASK-10/11/19/28/29 by SUBTASK-27/33/35
  and RESUME-7; HIST-9 by SEARCH-7/10; ISOL-25 by TERM-9; PROJ-22 by DEPLOY-4; PROJ-25 by PROJ-30;
  RECOVER-9 by RECOVER-13; DEPLOY-10 by STORE-23. Some are fine ("the retired UI-44, so …"). Others
  rest behaviour on dead text (DEPLOY-8's "(GUARD-8)", PRIO-2's ISOL-7, INTR-4's UI-44).
  → Go through the list. Where the citation is the *reason*, cite the live successor. Where it
  only says "this replaced X", move it to the intro. Consider a SPEC lint that warns when a live
  entry cites a retired ID without the word "retired" next to it.
- **`lib/` cites 9 retired IDs in 16 places as the reason for live code**:
  `lib/elia_web/chat_status.ex:8,9,53,149` (UI-44, UI-50); `lib/elia/preview.ex:422` (UI-44);
  `lib/elia/store.ex:685` (DEPLOY-10); `lib/elia/projects.ex:249` (SERVE-7);
  `lib/elia/explorer.ex:386` (SERVE-6); `lib/elia/skills.ex:8` (PROJ-17);
  `lib/elia/agent/session.ex:24` (SESS-20); PROJ-23 in `new_project.ex:7`, `dashboard_live.ex:184`
  and `project_live.ex:167`; PROJ-24 in `chat_settings_live.ex:1374` and `chat_live.ex:2432,2490`.
  → Re-cite each to the live requirement.
- **Tests cite 18 retired IDs.** Most say so ("the retired SUBTASK-11",
  `test/elia/chat_done_test.exs:348`). Some read as live claims, e.g. PROJ-23 in
  `test/elia_web/live/project_live_test.exs:180`, PROJ-24 in `test/elia_web/live/dashboard_test.exs:352`,
  and ISOL-7 in `test/elia/shell_test.exs:582`.
  → Mark each "(retired)" or re-cite it.

## 4. Sharpness

**S1. History and "today" inside live requirements (SPEC-13).** The `*Changed:*` notes are gone,
but about 40 live requirements still state history. The plainest:
- LIMIT-9 `turn-limits.md:92-93` "instead of ending with an error (LOOP-3), where it used to end"
- APPR-16 `tool-approval.md:112-113` "The `path read` and `path write` kinds this requirement used to allow …"
- CSET-5 `chat-settings.md:43` "the control that used to sit in the composer"; CSET-8 `:63` "no longer holds"
- SESS-8 `agent-sessions.md:63` "in place of the 'Stopped.' notice it used to broadcast"
- UI-54 `chat-ui.md:683`, UI-77 `:39` ("no longer leads here")
- VISION-4 `image-input.md:34`, ISOL-12 `command-isolation.md:141`, SUITE-6 `test-suite.md:49`,
  VERIFY-8 `verification.md:68`, VERIFY-9 `:81` ("today's 10 minutes, now a setting"). All are
  anchored to "today".
- DONE-1 `chat-done.md:31` and TITLE-1 `chat-titles.md:27` ("every chat saved before this
  feature"), STORE-12 `persistence.md:140` ("the order was … before this change"). These are
  compatibility statements, and they belong in `## Stored data`.
- BROWSER-2 `browser-tests.md:22` ("`assets/package.json` no longer carries it").
- DEPLOY-11 `deployment.md:509-512` is a whole live requirement that only records a retirement
  ("`Elia.Guarded` and GUARD-1 … are retired"). It has no behaviour to test.
- The index row for VISION (`README.md:124`) says "asked what it is asked today".

→ Restate each as behaviour. For example, LIMIT-9: "… pauses instead of ending (LOOP-3)".
VISION-4: "is sent the UPLOAD-10 path line and no image". Move the "saved before" clauses into
`## Stored data`. Retire DEPLOY-11 and move its sentence into the intro. A lint for `used to`,
`no longer` and `today` inside entries would catch new cases.

**S2. Requirements that are several requirements (SPEC-12).** 57 live entries run over 150 words
(STORE-1 is long only because of its table, which is fine). The worst are: STOP-2
`stopped-turns.md:30` (270 words, one sub-rule per stop kind), UI-103 `chat-ui.md:287` (266),
SESS-44 `agent-sessions.md:237` (257), ISOL-13 `command-isolation.md:175` (252), COMPACT-29
`compaction.md:169` (238), STORE-6 `persistence.md:112`, DEPLOY-19 `deployment.md:210`, DEPLOY-26
`:433`, UI-78 `chat-ui.md:619`, EXPL-24 `file-explorer.md:144`, LIMIT-12 `turn-limits.md:126` and
HIST-2 `chat-history.md:35`.
→ Split them with reserved IDs: STOP-2 into one ID per stop kind; UI-103 into its triggers and
its render and close rules; ISOL-13 into one ID per bind group.

**S3. SPEC-11 is scoped to a change, not to a spec.** SPEC-11 (`spec-hygiene.md`, A requirement
section) applies to "a spec whose change alters a shape". `README.md:47-49` says "a spec whose
feature keeps state … carries a `## Stored data` section". The README's own Format block says
"(when a change alters a stored shape)". So whether a stateful spec must carry the section depends
on its last edit, which no reader can check.
→ SPEC-11: "A spec whose feature writes state that outlives the process has `## Stored data`:
the shape, where it lives, what a missing key reads as, and whether older data still loads."
Make the README's Format block say the same.

**S4. `:extension` vs `:core` (old S5), still open.** Merge the two classes into one
"workspace" class, or state the behaviour that tells them apart.

## 5. Duplication

**D1. The terminal mark is specified four times (open).** UI-111 `chat-ui.md:249`, ACTIVE-13
`active-chats.md:94`, PROJ-59 `projects.md:281` and DASH-15 `dashboard.md:99`. The worktree mark
(WTREE-1) still appears on only some surfaces.
→ Write one "chat row marks" requirement in UI that lists the surfaces. Each surface's spec keeps
only its id prefix.

**D2. The row menu and rename-in-place are specified twice (open).** ACTIVE-8 `active-chats.md:59`
duplicates UI-103 `chat-ui.md:287`, and ACTIVE-10 `active-chats.md:75` duplicates UI-104
`chat-ui.md:306`.
→ Define both once (in TITLE, or in a new "Chat rows" spec), and have the other spec reference it.

**D3. SPEC-17 and TRACE-8 are word-for-word identical** (`spec-hygiene.md:129-131`,
`test-traceability.md:38-40`).
→ TRACE-8: "The traceability lint runs as SPEC-17 says."

**D4. `chat-ui.md` is 991 lines** and holds the chat list, the menus, the composer and sub-task
rendering. → Split out "Chat list". SPEC-1 ties one prefix to one file, so a split means a new
prefix and retired-with-pointer UI IDs.

**D5. SPEC-22's release rule is stated twice, and the copies disagree.** The `spec-hygiene.md`
Out-of-scope bullet (`:232-235`) says "the store keeps a number until the corpus defines it". It
then allows `rmdir` anyway, which repeats SPEC-22 as required behaviour under Out of scope
(SPEC-14). `README.md:13` still says an unused reservation "is left unused".
→ Delete the Out-of-scope bullet. README: "a number you reserve and don't use is released by
removing its reservation (SPEC-22)".

## 6. Corpus structure

- **Index vs disk:** 73 spec files, 73 rows, every link resolves, and the plan is listed. No
  section outside SPEC-10's shape, no `Status:` value other than `Implemented` or `Retired`, and
  no ID is defined twice. No spec cites an ID that no spec defines.
- **T1. Coverage that rests on a Tests-section claim alone (old G3).** These 13 live IDs appear in
  no file under `test/` and on no `No test:` line, so they pass TRACE only through a range or a
  prose claim: APPR-5, APPR-6 (`tool-approval.md`), STORE-8, NET-2, PUSH-6, PUSH-10, TERM-6,
  LLM-8, LOCAL-12, FEED-8, CONN-3, PREVIEW-14 and FOLDER-9. LIMIT-4 is now cited.
  → Cite each in the test that covers it, or move it to a `No test:` line. Then tighten TRACE: an
  ID inside a `## Tests` range counts only if some test file cites it. That closes the TRACE-9
  hole mechanically.
- **N8. Stateful specs still without `## Stored data`** (SPEC-11, read as S3 proposes):
  `stopped-turns.md` (writes `meta.stopped` into the saved chat, STOP-2); `chat-ui.md` (browser
  `localStorage` keys `elia:draft:<id>` `:527`, `elia:compact-view` `:808`, the drawer state
  `:172`); `auto-reconnect.md` and `bundle-refresh.md` (`sessionStorage` counters,
  `auto-reconnect.md:31`, `bundle-refresh.md:43`).
  → A three-line section for each. For browser storage, say "per browser; a missing key reads as
  the default".
- **Numbering holes:** UI-102 and DEPLOY-45 are still spent. No change is needed.

## Suggested order of work

1. N1 (resume vs waiting) and N2 (the dead task card in UI-58, ASK-9 and INTR-4): behaviour is
   misdescribed, and N1 can drop a user's pending decision.
2. N3 (one origin rule) and G1 (spawn point): security- and robustness-relevant.
3. T1, the retired-ID re-citations (§3) and D5: mechanical, and a lint can hold them afterwards.
4. S1-S3 and D1-D4: editorial, best done one spec per commit.

---

*Committed as a snapshot. N1 was fixed while this was being read: the spec is
`specs/auto-resume.md` RESUME-9 to RESUME-11 (a7afcd2) and the code is 07896b0,
so a turn that was waiting for the user now comes back waiting for them. The
other findings above stand as written.*

---

## Resolution of the seven points left open (chat CcD7f5b23S91)

The seven findings the user carried over from this review, each with what was
decided and what the tree says now. Point 3 needed no decision: the review was
reading a state the tree had already left.

| Point | Finding | Decision | Where it is now |
| --- | --- | --- | --- |
| 1 | N3 / C3, forwarded-header origin rules | One rule, and it is a trusted peer's | **SOCK-6** (`socket-origin.md`): `X-Forwarded-Proto` and `-Host` are read only from a peer `ELIA_TRUSTED_PROXIES` names, empty by default; **RECOVER-13** and **SERVE-5** cite it and no longer read a header of their own. `EliaWeb.TrustedProxy` is the one place that reads either, and SOCK's *Out of scope* no longer contradicts the two. Tests: `trusted_proxy_test.exs`, plus the trusted/untrusted halves in `recovery_test.exs` and `preview_host_test.exs` |
| 2 | G1, spawns outside `Elia.Shell` | Both go through it, unjailed, and a requirement says so | **ISOL-42** (`command-isolation.md`): the sweep's git and a new project's repository. `worktrees.ex` and `projects.ex` call `Elia.Shell.run/2` with `jail: false`, `quote_arg/1` is one rule in `Elia.Shell`, and **PRIO-2** now names `run/2` instead of the private `execute/3` and drops retired ISOL-7 |
| 3 | N4, ISOL-32 vs ISOL-33 | Nothing to change — already consistent | ISOL-32 (`command-isolation.md`) says a `jail: false` call where no jail would be built is an ordinary one, ISOL-33 agrees, and `turns_jail_off?/2` (`skills/shell.ex`, `skills/terminal.ex`) requires `Elia.Shell.jailed?/1`, with a test per branch (`shell_test.exs`, `auto_approve_test.exs`). That landed in `91a0ee0`, before this review was read |
| 4 | G6, `uploads/` in another project's tree | Ignored everywhere, which is what the spec already promised | **UPLOAD-16** (`file-uploads.md`) and **PROJ-65** (`projects.md`): a new project's folder is given a `.gitignore` naming `uploads/`, only when it has none of its own |
| 5 | S5, `:extension` vs `:core` | One class | **WS-1** names three classes and says why the skills folder is the core one; **WS-3** is retired with its reason; `Workspace.classify/2`, `Elia.Skills` and `Elia.Explorer` lose the clause |
| 6 | D1, D2, duplicated row marks and menu | `chat-ui.md` is the one owner | **UI-103, UI-104, UI-111, UI-115** state each rule once and name the id scope of every surface; ACTIVE-8, ACTIVE-10, ACTIVE-13, ACTIVE-14, PROJ-59, PROJ-64, DASH-15 and DASH-16 are retired to them, and the citations in specs, code and tests point at the live id |
| 7 | D4, splitting `chat-ui.md` | No | The corpus already says so: `specs/spec-hygiene.md`'s *Out of scope* has "no splitting `chat-ui.md`". A split would spend ~38 UI numbers, retire them, and churn citations in ~35 test files for no behaviour |
