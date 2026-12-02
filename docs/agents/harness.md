# Harness and guardrails

Read this before editing `lib/`, `config/`, `test/`, `mix.exs` or `skills/`.

Specs: `specs/deployment.md`, `specs/hot-reload.md`, `specs/verification.md`, `specs/workspace-policy.md`, `specs/folder-skills.md`.

## What needs approval

- `skills/**` changes apply without asking, but a folder skill's tools always ask the user before running.
- Elixir changes (`lib/`, `config/`, `test/`) need the user's approval.

## The instructions the prompt carries

- The system prompt is the base prompt, then `AGENTS.md` (SKILL-10), then one section per skill (SKILL-5); `Elia.Skills.system_sections/2` builds it and `Elia.LLM.Context`'s breakdown sizes each piece. Measured in this tree: the base prompt ~150 tokens, `AGENTS.md` ~3.9k, the eleven skill sections ~4.4k, so `AGENTS.md` is the single biggest thing a chat reads every request.
- That text is **pinned by tests and specs**, so compressing it is not a free edit: `test/elia/self_modification_test.exs` (`the project's AGENTS.md carries the worktree recipe`) asserts ~13 exact phrases in `AGENTS.md`, `test/elia/skills_test.exs` the `bin/preview`/`ELIA_PREVIEW_THEME=dark`/`ELIA_PREVIEW_WIDTH=430` ones, and DEPLOY-28 to DEPLOY-30, VERIFY-11 (the timeout default and maximum), PREVIEW-9 and DONE-6 each pin a fact to `AGENTS.md`. The skill sections are pinned the same way by their own tests (`harness_test`, `shell_test`, `tasks_test`, `chats_test`, `working_directory_test`). Check both before cutting, and run the suite rather than judging the edit a docs one.
- The details behind a compressed bullet belong in this file: it is read on demand, where `AGENTS.md` is read every request.

## The tools a command has

- Installed by the user for the shell tools (Debian, `apt-get`): `rg` 14.1.1
  with PCRE2 (that one was already there), `jq` 1.7, `shellcheck` 0.10.0,
  `delta` 0.18.2, and `fd-find`, whose binary Debian installs as
  `/usr/bin/fdfind` — there is **no `fd` on `PATH`**, the
  `ln -s /usr/bin/fdfind /usr/local/bin/fd` that would give one has not been
  run, so a command has to call `fdfind`. `bash`, `tmux`, `python3`,
  `node`/`npm`, `curl`/`wget`, `git`, `rsync` and `htop` were there already.
  `delta` is not wired into git config: it is for the user reading a diff, not
  for a chat, so nothing routes a chat's `git diff` through it.
- **A chat cannot install one.** A jailed command has no `/var` at all, so
  `apt` has no package lists and nowhere to write a cache, `/usr` is bound
  read-only, the project's allowlist holds no `deb.debian.org`, and `sudo`
  wants a password. A new tool is the user's to add from a normal terminal
  (`sudo apt-get install -y <pkg>`), and the chat says so rather than trying.
- **Where an install has to land to be visible.** The jail binds `@toolchain`
  — `/usr /lib /lib64 /bin /sbin /etc` — read-only (ISOL-1, ISOL-13), and of
  `$HOME` only `~/.mix`, `~/.cache/ms-playwright` and the Playwright node
  packages (ISOL-4, ISOL-5). So an apt package, or an `npm -g` one (which
  lands in `/usr/local/lib/node_modules`), is inside the jail, while anything
  installed into `$HOME` — `pipx`, `pip install --user`, `~/.cargo/bin` — is
  not, even though `/home/<user>/.local/bin` is on the `PATH` the jail
  inherits. The rule a chat carries is the compressed bullet in `AGENTS.md`.

## The live tree and a chat's own worktree

- The live tree (`Elia.Workspace.runtime_root/0`, `config :elia, :runtime_root`, default: where the server was started) is where the server runs, where the code reloader reloads and where Elia's data (`.elia`) lives (DEPLOY-2). It is also the workspace of every chat in Elia's own project: the file and shell tools resolve against it and `ctx[:workspace]` is it (DEPLOY-1, PROJ-12), and a jailed command is confined to it (ISOL-13).
- A chat in Elia's own project makes **its own** worktree before it changes anything (DEPLOY-28) — a spec draft, an `AGENTS.md` edit and a doc included, not only code — because the live tree has to stay clean: what a chat leaves uncommitted there is neither deployed nor, since DEPLOY-37, refused — the next deploy puts it aside in a git stash and goes on — so a draft or a stray edit left there simply leaves the tree the user is looking at, and turns up in `git stash list`. The worktree is `<live tree>/tmp/worktrees/<chat id>` — gitignored — on branch `chat/<chat id>` forked from the trunk `master`, with `deps`, `_build` and `assets/node_modules` copied into it (DEPLOY-29). A copy made before a dependency landed is incomplete, and `mix` then stops before it runs anything — `Unchecked dependencies for environment test: dialyxir` is what it printed when the trunk gained `dialyxir` after a worktree's copy — so run `mix deps.get` in the worktree. A command whose output was redirected (`mix credo --format=json > tmp/x.json`) leaves an empty file behind when `mix` stops like that, so read the exit status and the file's size rather than an empty file as a clean run. Nothing creates it for the chat: the harness makes no worktree and no branch (DEPLOY-1), `Elia.Deploy` no longer has a `workspace/2` for a chat, and a chat's workspace is the live tree whether the tree is set up for deployment or not, so a change made outside a worktree would land in the tree that runs. `spawn_task` returns as soon as the child has started and the parent goes on working; several children run at once (SUBTASK-2, SUBTASK-27, SUBTASK-33), and since they all work in the live tree they must keep their work in their own worktrees and branches — the `chat/<sub-task id>` branch is what a parent merges (SUBTASK-23).
- A draft written in the live tree before the worktree existed is moved into the worktree when the worktree is made, and the live tree is put back as it was — `git checkout -- <paths>` for the tracked files and the files the draft added deleted — so `git status --porcelain` printed in the live tree says nothing. Check that before the commit and again before the merge. This is the mess that blocked the user's deploy more than once, and leaving it there still loses the change rather than failing loudly: a deploy stashes it out of the way (DEPLOY-37) and the file is gone from the tree the chat was reading.
- A chat whose worktree has been swept (WTREE-5, an hour after the chat was marked done) is left with a **working directory that no longer exists**, and every `shell` call then fails with an empty error and exit 2 — `pwd` included. Move back with `cd` to the workspace root before anything else. The branch went with the worktree (WTREE-9, and only once its work is in `master`), so a chat resumed after the sweep makes itself a fresh worktree and a fresh `chat/<chat id>` branch, which is free again — and its earlier commits are in `master`, not lost.


- A sub-task forks the branch its brief names (its parent's, `chat/<parent id>`), so it sees what its parent has committed; its work stops at its own branch, for the parent agent to merge itself (SUBTASK-23, SUBTASK-25).
- The instruction a chat carries is in `AGENTS.md`'s worktree bullet (DEPLOY-28 to DEPLOY-30); the `self-modification` skill that carried a second copy of it is retired (SKILL-9, PROJ-17). A tree whose trunk `master` is checked out can't be pushed to (`git push . HEAD:master` is refused for a checked-out branch), so the worktree route can't finish there and the chat says so and asks the user rather than editing the live tree (DEPLOY-30). A deploy needs the tree set up for deployment (checked out on `live`, `master` at or ahead of it, DEPLOY-14, `Elia.Deploy.deployable/1`), which is what makes the worktree route work. Set it up once with `git checkout -b live` and `git branch master`; a tree whose trunk is behind `live` needs `git branch -f master live` once. Removing the finished chat's branch afterwards takes `git branch -D`, not `-d`: the live tree's HEAD is `live`, not `master`, so `-d` refuses with "not fully merged" even after `git push . HEAD:master` has landed the work. Check the work is in the trunk first (`git merge-base --is-ancestor "chat/$ELIA_CHAT_ID" master`), then `-D`.
- **Another project's tree** is edited the same way, but the rule for it has to be in *that* project's `AGENTS.md`: DEPLOY-28 names Elia's own project, and a chat of another project is given that project's file rather than this one (SKILL-10, PROJ-12). `/home/ai/stem` — a plain Phoenix project whose chats work in the tree its server runs from — now carries the recipe there (its `master`, `318d549`), after its live tree was found parked on one chat's branch and, minutes later, on another's: several chats sharing one tree and its one checked-out branch is the hazard, and half-done work sits in the tree that runs. Its recipe differs from this one where the project does — no `live` branch and no deploy, so the merge is `git push . HEAD:master` from the worktree and the user restarts `mix phx.server` — and `git branch -d` refuses there as it does here (that tree's HEAD is another chat's branch, not `master`), so it is `-D` after `git merge-base --is-ancestor`. A chat in Elia's own project reaches another project's tree only by absolute path and only with the jail off (`cd` stops at the workspace, ISOL-31).
- **Elia's own API token** — the one `EAPI-2` requires and Stem sends as `x-elia-token` — is generated into the settings database, `~/.local/share/elia/settings.dets`, under the key `:elia_api` as `%{token, max_text_bytes, operator_chat_id}` (`Elia.Api.Config.key/0`), and the settings page shows it. Without the page, copy it rather than opening the live one, which the server has open: `cp ~/.local/share/elia/settings.dets /tmp/s.dets`, then in an `elixir -e` — `{:ok, t} = :dets.open_file(:s, file: '/tmp/s.dets'); :dets.lookup(t, :elia_api)`. The settings database is bound into no jail (ISOL-5), so this is a command with the jail off — the one call the user is asked about every time (ISOL-32) — or the token off the settings page, which shows it. The token is also in `/home/ai/stem/.env` as `ELIA_TOKEN`, that project's secrets file (SECRET-1, gitignored), and nothing in Stem loads a `.env` itself: `config/runtime.exs:100` reads `ELIA_TOKEN` and `ELIA_URL` only from the environment, so the value reaches Stem when a chat of that project starts `mix phx.server` (SECRET-5) or the user sources the file by hand. A `curl` against the route with an empty body is the cheap check of a token — `422` means accepted and nothing ran, `401` means refused, and neither starts an operator turn (EAPI-2, EAPI-3).
- **The operator log** — what the Elia API's operator was asked and what it answered, newest first — is `.elia/operator_log.term` in the live tree (`Elia.OperatorLog.path/0`), `:erlang.term_to_binary/1` of a list of entry maps (`%{at: DateTime, text:, source:, status:, reply:}`). `.elia` is out of a jailed command's reach — it reads there as an empty directory — so reading it is a `jail: false` call, and decode it with `:erlang.binary_to_term/1`, **not** `binary_to_term(b, [:safe])`, which raises `invalid or unsafe external representation` because an entry's `source` atom (`:api` or `:page`) is one a fresh VM has not loaded — the `DateTime` structs decode fine there, since Elixir loads their atoms. That log, not the operator chat, is the cheap way to see what the operator actually answers a caller (OPLOG-7).
- A chat's `shell` calls run in its chat's working directory (`cd`, WD-1), so **removing a worktree removes the directory that chat is working in**: after `git worktree remove`, every later command of that chat fails before it starts — `git -C <live tree> …` included, since a shell cannot start in a directory that is gone. Move the chat back first, with the `cd` tool and the live tree's absolute path, and let the next step run the commands.
- The `cd` tool takes effect from the **next** step (WD-9), so a `cd` and a command that needs it must not share a message: the command runs in the old directory. When the old one is the live tree, that is a command run against the live tree — a `git checkout -- <paths>` meant for the worktree put the live tree's files back instead. Keep scratch under the worktree's own `tmp/` rather than `/tmp`, too: each `shell` call gets a fresh `/tmp` of its own (ISOL-2), so a file copied there in one call is gone in the next.
- A finished chat's worktree and branch are no longer removed by the chat. The server's sweep (`Elia.Worktrees`, WTREE-5 to WTREE-12) removes a worktree once its chat has been marked done for an hour (the chat's saved `updated_at`, `min_age_ms` in `config.exs`) and nothing in it is uncommitted, deletes `chat/<chat id>` only when that branch is in `master`, and removes the worktree of a chat that was deleted once the worktree itself is an hour old. Each one holds a copy of `deps`, `_build` and `assets/node_modules` — about 265 MB in this tree — so `tmp/worktrees` grows with every chat that changed code until an hour after it was marked done. Removing one by hand before then is safe once the branch is in the trunk (`git rev-list --count master..chat/<id>` is `0`, and `git status --porcelain` inside the worktree says nothing) and not while the chat is `working`, since its worktree is the directory its commands run in: `git worktree remove tmp/worktrees/<id>` then `git branch -D chat/<id>`. A stale `.git/packed-refs.lock` in the shared git directory fails that `-D` with `Unable to create … File exists` — the lock is what to remove, not the branch (the lock bullet below) — and the `.tasks/<chat id>/` scratch beside the worktree is stale with the chat.
- **Never** edit `lib/elia/harness.ex` or `lib/elia/workspace.ex` to weaken the guardrails.

## Reviewing a branch before it merges

- A change in Elia's own project lands by merging its branch into the trunk (DEPLOY-13), and the branch is reviewed before that merge, with the merge waiting for it (`specs/branch-review.md`, REVIEW-1). The review is a sub-task (§ *Waiting on a sub-task*): `spawn_task` it with the branch and the trunk in its brief, and on your own model, as every sub-task runs — the tool takes no `model` (SUBTASK-6). Nothing enforces this: it is the instruction `AGENTS.md` carries, and the merge is still the chat's own `git push . HEAD:master` (DEPLOY-13).
- What the review is told to do: read the diff from the trunk to the branch's tip (`git diff master...chat/<chat id>`), the specs that diff touches and the tests those specs name, and change nothing — no file edited, no commit, no merge: it is a reader, and the branch is another chat's work. Its findings are its last message, and it says plainly whether the branch should land, or that it found nothing to change (REVIEW-2). A review that found nothing says so rather than inventing findings; a review is advice, and `AGENTS.md` asks for one on every branch that merges.
- Then `await_task` it (SUBTASK-27): a review already under way is waited for, not replaced, so a second one is never spawned over it (REVIEW-5).
- What the user decides on is the reviewer's own words, so they go to them with the merge itself in one `ask_user` (ASK-1): the findings, and whether to merge the branch now. Merging before that answer is what the instruction forbids — the review is a gate the *user* holds, not one the harness holds (REVIEW-3).
- A review is of one revision: a commit on the branch after it — your fix of what it found included — leaves a tip nobody has read, so the revision about to land is reviewed again (REVIEW-4).
- The review runs as an ordinary child chat (its own `chat/<child id>` branch, its transcript in the chat list): its briefing says not to commit, which is what the child preamble otherwise asks for (SUBTASK-38), so its last message is the whole of what it hands back.

## Reserving a requirement ID

- Before drafting a spec change, run `bin/reserve <PREFIX> <count>` (SPEC-19 to SPEC-25): it prints the IDs to draft with and reserves each by making an empty directory under `elia-reservations/` in the repository's git directory (`git rev-parse --git-common-dir`). For a chat that is the live tree's `.git`, shared with every worktree of the project, which is what makes the reservation one every chat reads (SPEC-21) and what keeps it out of `git status --porcelain` (SPEC-22).
- A chat's jailed command reaches that store only because the jail binds the repository's git directory behind a worktree's `.git` pointer file (ISOL-4) — and it does that only when the workspace is inside the runtime root. A probe run with `runtime_root` at the worktree itself takes the "another project" branch of `Elia.Shell`'s bind list and binds no git directory, so a jailed `git` there fails with `fatal: not a git repository` and a reservation quietly falls back to the corpus (SPEC-25). Point `runtime_root` at the live tree when testing this, as `Elia.CommandIsolationTest`'s chat-worktree describe block does.

## The directories a project's jail holds

- A project names the directories its chats' jails hold beside the workspace
  (PROJ-60, ISOL-34): `Elia.Projects.jail_dirs/1` reads the stored list and
  `Elia.Projects.JailDirs` parses the page's lines (`ro:` in front for
  read-only), refusing Elia's own data and the settings database and any
  directory that holds either (PROJ-61, PROJ-62). The paths flow as `ctx[:jail_dirs]`
  — `Elia.Agent.Session` builds them into the loop opts from the chat's project
  (ISOL-15) and `Elia.Agent.Loop.context/2` carries them into the tool context,
  which is a **fixed map**: a key that is not added there is `nil` for every
  tool, however the session sets it —
  into `Elia.Shell.run/2`'s `:jail_dirs`, which `Elia.Shell.jail_args/3` binds
  *after* the workspace and *before* the mask over a live tree's `.elia`, so the
  mask always wins (ISOL-36). A terminal's session takes the same option
  (`Elia.Terminal.start/2`), and `Elia.Skills.Folder` passes it for a script tool.
- A caller that carries a `nil` where a list belongs (`ctx[:jail_dirs]` with no
  project) must not break the argv: `jail_dir_args/1` wraps whatever it gets, and
  a `nil` binds nothing. Worth knowing because `Keyword.get(opts, :jail_dirs, [])`
  returns the `nil` when the key *is* there and holds one.
- `cd` into one of those directories while the chat is jailed (WD-14, WS-10) goes
  through `Elia.Workdir.resolve/4`'s `:allowed` option, which the session fills
  from the same list and only while the jail is on. Every other path judge — the
  Files page, a folder skill's instruction read, the `image` skill — still calls
  such a path `:outside` (WS-1, WS-8); don't "fix" that without a spec.

## Editing a requirement

A requirement can carry its retirement reason in the same entry as its text —
`... (SUBTASK-33).~~ Retired: there is no task card (UI-43).` — so a script that
strips something out of a requirement (a `*Changed:*` note, SPEC-13) must keep
everything from the marker to the end of the block. Cutting to the end of the
entry takes the reason with it, which is a retired requirement with nothing
saying why (SPEC-5); that is how UI-44 in `specs/chat-ui.md` lost its reason
once, and `grep -c '~~'` before and after is the cheap check.

## Tests

- Debugging the harness itself: every `shell` tool call gets a fresh `/tmp` and pid namespace of its own (ISOL-2), so a script one call writes is gone by the next — write the script and run it in the same command, and have it print what you need.
- A turn is not verified: nothing runs `mix test` for you at the end of a turn, and nothing is rolled back. Run the tests — `mix test`, or plain `mix precommit` (a command never inherits the server's `MIX_ENV`, ISOL-24) — before finishing a change; a deploy runs the full suite in the live tree again (DEPLOY-5). A change you judge safe without a run — a docs, spec or comment edit — may skip it, with a line in your last message saying why the skip was safe (`AGENTS.md`).
- A chat's own worktree fails the same **five** tests on this machine whatever the branch holds, because the environment rather than the code decides them: SOCK-1, SOCK-3 and SOCK-5 (`test/elia_web/socket_origin_test.exs`, the install's `ELIA_ALLOWED_ORIGINS`) and the two DEPLOY-33 restarts (`test/elia/deployment_test.exs`, where the live tree has a deployed server, so `Elia.Deploy` sees one it could restart). A partitioned `mix precommit` reports some of them as a partition that failed and passed on the retry, which is the same thing. Check a failure of that shape against clean `master` in that worktree — `git stash`, run the two files, `git stash pop` — rather than chasing it as the change's.
- A suite run from a chat in the live tree inherits the environment of the running server, and two variables in it fail tests that have nothing to do with the change: `ELIA_ALLOWED_ORIGINS` fails the three `EliaWeb.SocketOriginTest` tests that want `check_origin` to be `:conn` (the handshake is refused with 403 instead of upgraded), and `ELIA_SUPERVISED` fails two `Elia.DeploymentTest` restart tests. `env -u ELIA_ALLOWED_ORIGINS -u ELIA_SUPERVISED mix test <files>` shows the real result; neither is a fault in the change.

## Waiting on a sub-task

- `await_task` can outlast the harness's own request: in one chat both `await_task` and `ask_user` came back as "the harness crashed while running this tool" at the boundary, while the sub-task itself carried on untouched (a turn's end, a stop or a crash doesn't end one — SUBTASK-16). Polling survives that: a `shell` call of `sleep 280`, then `list_chats` with `children: true` for its `status`, and its `report.md` beside `brief.md` when it reaches `done`. It costs a round trip per few minutes, and nothing is lost either way, since the child commits on its own branch.
- After an app restart, `await_task` can come back early with a stale summary — a
  message the child sent before the restart, not its result — while the child is
  still working, and for a child that is already `done` it can give an earlier
  message rather than its last. The wait is not lost: check `list_chats` with
  `children: true` for its `status`, or `read_chat`, whose header says `working`
  or `done`, and await again. A summary that reads like a mid-task remark is the
  tell, and nothing about the child's work is affected.
- Merging a child rewrites its commits, so after `git merge --ff-only chat/<child id>` and a rebase, `git branch -d chat/<child id>` refuses with "not fully merged": the child's branch tip is no longer an ancestor of yours. Check the work is in `master` (it is — the merge was a fast-forward) and delete with `-D`. Same for your own branch once `git push . HEAD:master` has landed it.

## Sub-tasks: what not to reintroduce

Compressed out of `AGENTS.md`'s sub-task bullets, which now keep the rule and the pointer. A sub-task is an ordinary chat whose chat is marked done or not, and nothing else about it is special, so none of these may come back:

- A task status vocabulary (`running`, `blocked`, `failed`, `unfinished`, `cancelled`): a task ends when its chat is marked done (`specs/subtasks.md`, SUBTASK-33), and its own chat's status is the only status there is (`EliaWeb.ChatStatus`).
- A per-task watcher, a registry of running children or a per-task entry (retired SUBTASK-28, SUBTASK-31): a parent lists its children with `list_chats`'s `children` (HIST-2, `Elia.Store.children/1`).
- A child-only step or time limit: a child runs under the same turn limits as any chat (`specs/turn-limits.md`).
- A `finish_task` tool: `mark_done` ends it (DONE-6), and `list_tasks` as a listing: `list_chats` with `children` is the listing.
- A parent-side record of a child's commit and files: `await_task` gives `{"task_id", "summary"}` and nothing else (SUBTASK-9), and what the parent merges is the child's own branch (SUBTASK-23).
- A brief or report kept anywhere but `.tasks/<n>/brief.md` and the `report.md` beside it, which are scratch and never committed (`.gitignore` holds `/.tasks/`).

## Recovery

- There is no checkpoint to roll back to (`specs/checkpoints.md`, retired): a chat's work is on its own branch, and a deploy refuses to load a tree whose suite or compile fails (DEPLOY-5, HOT-4). `/recover` is back for the failure that gate does not catch — a deploy that passes its suite and still leaves the UI unusable: plain HTML, no bundle and no JavaScript, putting the app back on a revision it has already run (RECOVER-10..RECOVER-15, DEPLOY-25, DEPLOY-26, `specs/recovery.md`).

## Deploying

- A deploy is the only thing that loads code into the running app (DEPLOY-8): a request recompiles and loads nothing, so edits stay invisible to the running app until a deploy. Browser live reload doesn't watch `lib/` either. Reload the page after a deploy to see UI changes.
- A hot reload keeps running state (DEPLOY-6), so a change that adds a *key* to a map a long-lived process holds — a session's `settings` map (SESS-41), a compaction state, task metadata — breaks every chat whose process was started before the reload: the new code reads a key the old state's map does not have. A `KeyError` on a field read is what it looks like, and a page that reads one on mount 500s for every chat with a live session (this happened with the network setting, `030e615`: `ChatLive`'s `snapshot.settings.network` took down `GET /c/<id>`). Read such a map with its defaults filled in under what the state holds (`SESS-47`, `Elia.Agent.Session.settings/1`) so an old state reads the new key at its default; a restart is safe without it, since the new code builds the sessions.
- **Merging your work into the trunk is your step; deploying is the user's.** When a change is done: commit it, rebase on `master` if the trunk has moved, then `git push . HEAD:master` — fast-forward only, so the trunk must be an ancestor (DEPLOY-13). `AGENTS.md` says it, and there is no skill that says it a second time (SKILL-9, PROJ-17). The harness never merges your branch. A spec ID you drafted is not reserved while you work: a chat that merged in the meantime may have taken it — a `DEPLOY-37` of mine landed as another chat's stash work and my unlanded requirement became `DEPLOY-40` — so after the rebase, check the IDs your commit adds against `master` and renumber your own. An ID that never reached the trunk was never anyone's, and one the trunk already carries is not yours to reuse.
- The user then deploys from the Settings page (`Elia.Deploy.deploy/1`, DEPLOY-5..DEPLOY-7): Elia runs the full test suite in the live tree, fast-forwards `live` to `master` (rolling it back if the tests fail, HOT-4) and loads the result — by "Hot reload", which recompiles and loads the live tree keeping running state (DEPLOY-6), or by "Restart", which stops the runtime system with a non-zero status so `bin/serve` starts it again on the deployed code in a clean process (DEPLOY-7, RESTART-1).
- A git process that is killed — the harness kills a command that times out — leaves its lock behind (`.git/HEAD.lock`, `.git/index.lock`, `.git/packed-refs.lock`), and every git call in that tree fails until the file is removed. A merge that got as far as writing the index and the working files before the lock stopped it leaves the tree looking dirty, as if someone had left uncommitted changes there — which the next deploy would put in the stash with the user's own (DEPLOY-37), or, before that, be refused for. A deploy undoes such a half-merge itself and names the lock file (DEPLOY-38, DEPLOY-39), so removing the lock once no git is running is what lets the next deploy through. The Settings page's **Clear git locks** button does that without a shell — it removes the locks in the live tree's own git directory that nothing holds and that are older than a minute, and says which it left and why (`Elia.Deploy.clear_locks/1`, CONF-39, DEPLOY-46) — so a deploy refused for a lock can be unblocked from the UI. The button's `*.lock` glob covers the whole of that git directory, `packed-refs.lock` included, and every worktree of the repository takes its locks there, so a stale one stops git in a chat's own worktree too, not only in the live tree. A killed `git pack-refs` leaves a name no `*.lock` glob matches — `.git/packed-refs.new` — and git then fails with `unable to create file …/packed-refs.new: File exists` (on a `git branch -D` or a merge, after the lock itself is gone); removing that file is the fix, and the button does not see it. The undo is `git read-tree --reset -u <sha>`: `git reset --hard` needs the very lock that stopped the merge.
- What a deploy actually did is in the live tree's record, `.elia/deploy.json` (DEPLOY-23, DEPLOY-2): `last` is the operation that ended — its `result.error` is the message the user saw — and `running` is the one in flight, `null` when no deploy is running, so a failed `last` under `running: null` is a deploy that finished badly and must be fixed, not one still to be waited out. The jail masks `.elia` (ISOL-6), so from inside a command the data dir lists as empty and reading the record takes a `jail: false` call; the Settings section reads it through `Elia.Deploy.last_deploy/1`.
- A project's own page (`/p/<id>`) carries its **Push master** controls, one per
  remote its folder has configured (`Elia.Deploy.push/2`, `remotes/1`,
  `pending/2` — PROJ-56 to PROJ-58, DEPLOY-41 to DEPLOY-44): each sends `master`
  to that remote whatever branch the folder has checked out, and a folder with
  no remote gets no button and is told what is missing. It is not a deploy — no
  step, no record entry, no rollback — and it is the one command Elia runs
  **unjailed** (`jail: false`, DEPLOY-42), because what it needs is outside a
  command's jail on purpose (a credential helper, an SSH key, `~/.gitconfig`,
  ISOL-5). A jailed push could never authenticate; the command is fixed but for
  the remote name and runs with `GIT_TERMINAL_PROMPT=0`, so a missing credential
  comes back as git's message instead of hanging.
- Make all the edits for a change first, run the tests, then commit and merge — a multi-file edit is on the chat's branch, so the running app can't be broken halfway. Don't expect the change to be live until the user has deployed it.
- Not needed for `skills/**` (use `reload_skills`) or for tests and docs.
- A UI change — a template, `assets/css/`, a hook — can be seen *before* it is deployed: `bin/preview` in the chat's workspace screenshots its own code in a real headless browser, in the test env, and prints a Markdown image link per page (PREVIEW, `specs/ui-preview.md`). Nothing is deployed, no API key is involved and no live data is read; the pictures land in the gitignored `tmp/preview/`, and the running app serves a chat's own ones at `/preview/<chat id>/<file>` (PREVIEW-7). Paste the links into a reply to show the user. Preview in dark mode at a mobile width by default: `ELIA_PREVIEW_THEME=dark ELIA_PREVIEW_WIDTH=430 bin/preview …` (PREVIEW-3, PREVIEW-13). A preview's socket can be refused by the origin check, and on this machine is: `ELIA_ALLOWED_ORIGINS` is set for the install (SOCK-4), so a handshake from `localhost:<preview port>` is not in that list and the report ends with `WebSocket connection to 'ws://localhost:<port>/live/websocket' failed: … 403`. The picture is then the **first render only** — enough for markup that is right on first render (a status mark, a row), not for anything a live update draws, which needs the socket. Raising `ELIA_PREVIEW_WAIT` does not help it; unsetting the variable does — `env -u ELIA_ALLOWED_ORIGINS bin/preview …` leaves the endpoint with the host binding (`:conn`), and the handshake from the preview's own port is then accepted (the page's "Attempting to reconnect" notice in the picture is what says the socket is down, and it goes). The same check refuses a real-browser test run's socket on its own `ELIA_TEST_PORT` — `mix test --only real_browser` then fails every test with that 403 in its log, whatever the test does — so run that one with the variable unset: `env -u ELIA_ALLOWED_ORIGINS ELIA_BROWSER_TESTS=1 ELIA_TEST_PORT=<port> mix test --only real_browser`. `/settings`'s Deployment section renders only on a tree set up for deployment (CONF-19, DEPLOY-14), and a chat's own worktree is on `chat/<id>` rather than `live` — so a preview of `/settings` shows that section's warning and no deploy control at all. A picture of that section needs a live tree of its own: a throwaway preview test that points `:runtime_root` at `LiveTree.create/0`, clicks `#deployment summary` and screenshots it, deleted before the commit (a picture the chat wants to keep goes in the live tree's own `tmp/preview/`, which is served after a worktree is removed, PREVIEW-7). A chat's worktree has no remote of its own, so a picture of a project page's Push controls needs the project's folder to have one — `LiveTree.origin/3` gives a throwaway tree a bare remote outside it, the third
argument naming the remote so one folder can have two (DEPLOY-44) — and `#project-push-status-<id>-<remote>` only counts commits once something has been pushed from that folder, which one `Deploy.push/2` in the test's setup does. A project page needs a
project: `bin/preview /p/<id>` cannot show one that is not in the workspace's
registry, so a picture of it is a throwaway preview test that makes its own —
`Projects.create/2` on a `LiveTree.create/0` tree, deleted again when the test
ends, since it is written to the workspace's own `.elia/projects.term`. `PhoenixTest.Playwright.evaluate/3` returns the *connection* and hands the value to a function, so read a value out of the page with `evaluate(conn, js, fn value -> send(self(), {:value, value}) end)` and `assert_receive`.

## Editing a file

- `git commit -m` takes **one** argument: give a multi-line message through a heredoc, `git commit -F - <<'EOF' … EOF`. A bare newline inside the command ends it there and the rest of the message runs as its own command — the commit lands with a truncated message and the shell reports `No such file or directory` for the line after it. `git commit --amend -F - <<'EOF'` fixes the message without a second commit.
- A `git` that crashed leaves `packed-refs.lock` behind in the **shared** git
  directory (the live tree's `.git`, which every worktree of the project uses),
  and every later command that writes a ref — a cherry-pick's own cleanup after
  a rebase, `pack-refs`, `fetch` — then fails with "Another git process seems to
  be running in this repository". Check that file's size and its `mtime` against
  `date`: a 0-byte lock minutes old, with no `git` of yours running, is stale,
  and `rm`-ing it is git's own advice. A rebase can *look* successful and still
  be left mid-cherry-pick, because that cleanup is what failed, so run
  `git status` after one; `git cherry-pick --quit` clears the state, and the
  commit is already there.


There are no file tools, so a change is a `shell` command (SHELL-15). Two
things that cost a round trip each:

- `/tmp` belongs to the call, not to the chat: a scratch file written in one
  `shell` call is gone by the next (`ISOL-2`, `specs/command-isolation.md`), so
  write a patch and apply it in the *same* command — never in two.
- A hand-written unified diff is easy to get wrong, and `patch` reports it
  badly: `malformed patch` is your line counts, `Hunk #N FAILED` is your
  context, and a multi-hunk patch stops at the first hunk it cannot place,
  leaving the rest silently out. GNU patch 2.8 (Debian's) is stricter still: a
  patch whose own syntax is wrong (`malformed patch`) or one that ends early
  (`unexpected end of file in patch`) is rolled back **whole** — the hunks it
  already reported as `Hunk #N succeeded` included — and it leaves a
  `<file>.orig` beside the file, so the report says nothing about what landed:
  read `git diff`. A hunk that reports success *with fuzz*
  (`Hunk #1 succeeded at 27 with fuzz 2`) has matched the wrong lines: it
  applied somewhere near them and dropped or duplicated one, so treat fuzz as a
  failure, re-read the block, and delete the `<file>.orig` it leaves behind. For a multi-line block, prefer an
  exact-string replacement that fails when the text matches zero times or
  twice — `python3 - <<'PY'` with `assert s.count(old) == 1`, which is in the
  jail — and check the result with `git diff`.
- A replacement written from `python3` fails to match when the old text differs by
  a byte, and one written from `perl` fails when the old text holds an `@`: a perl
  string in double quotes interpolates, so a source line holding the module
  attributes `@scan` or `@list_max` has to be written as `\@scan` to match it. The
  file's own text is not a template.
- Quoting a block to replace it in a later call means quoting the file as
  `mix format` last left it: a formatter run reflows exactly the long line you
  are aiming at, so re-read the block after formatting rather than trusting the
  text from before it.

- `sed`'s `c\` cannot carry a line ending in a literal backslash: `\\` at the end
  of a `c\` text line ends the insert there, so the line after it is read as a new
  sed command (`unknown command`), and a line that begins with `w` is the *write*
  command — it quietly creates a file named after the rest of that line. For a
  multi-line block whose lines end in `\` (an Elixir string, say), splice it in
  with `awk 'NR==N{while((getline l < "/tmp/block")>0) print l} {print}' file`,
  the block written in a quoted heredoc so its backslashes stay literal, and then
  check `git diff` — and `git status`, for a file a `w` left behind.

## The terminal's keys

`Elia.Terminal.keys/2` hands a name to `tmux send-keys`, so what a name becomes
is tmux's business and not ours (TERM-30): `Esc` is `0x1b`, `Up` is `ESC [ A`
(and `ESC O A` in a pane that has application cursor keys on), `C-Tab` is `TAB`,
`C-Space` is NUL, `C-Up` is `ESC [ 1 ; 5 A`. tmux expands only the names it
knows and types the rest as literal text, so `send-keys C-Escape` writes the
seven characters `C-Escape` into the app — which is why the page's key bar
sends nothing but the name a button carries (TERM-44).

Measure rather than guess: a pane running
`bash --norc -c 'stty raw -echo; cat > out'`, one
`tmux -L <socket> send-keys -t <session> <Name> '|'` per name, and `cat -v out`
shows exactly what each name sends. The `stty raw` matters — in a cooked pty
`^C` becomes a signal and what is typed is buffered, so the file stays empty and
looks like nothing was sent.

## Claude Code in the terminal

`claude` lives at `~/.local/bin/claude`: a login shell finds it, the jail does
not, so the chat has to be unjailed (ISOL-31). A terminal's own working
directory is the workspace root whatever `cd` set, so start it in the worktree
itself: `cd tmp/worktrees/<chat id> && /bin/bash -lc claude`.

- A long prompt typed into it collapses to `[Pasted text #1]`; send the text and
  the `<Enter>` as two `terminal_send` calls, or the prompt never submits.
- What sits at its `❯` prompt after a turn — "fix C1 and C2 first" — is a
  *suggested* follow-up, not typed input: typing replaces it, and an `<Enter>`
  alone does nothing.
- `/login` is an OAuth flow the user has to finish: the CLI prints a URL and
  waits for the pasted code. The login is kept on disk (`~/.claude`), so
  stopping and restarting the terminal does not lose it.
- It has none of the harness's own tools — no `search_chats`, no `read_chat` —
  so it never sees an earlier chat. Put everything it needs in the prompt.
- Its session state, history and logs live under `~/.claude`, and it re-reads
  the filesystem as it goes: started inside this project's own chat terminal it
  has, at least once, left the outer agent's turn out of the saved transcript.
  Keep what you need from it in a file in the worktree.

## Adding a skill

Prefer a folder skill over changing Elixir code.

1. Create `skills/<name>/SKILL.md` with frontmatter (`name`, `description`) followed by instructions.
2. Optionally add `skills/<name>/tools.json` with script-backed tools and the scripts they run. The format is documented in `lib/elia/skills/folder.ex`.
3. Call `reload_skills` and fix any reported errors. New tools are available from the next step.
4. Tool input arrives in `$ELIA_INPUT` (JSON) and `$ELIA_ARG_<FIELD>`. Never splice it into the command.

Folder skills don't need a spec. Built-in skills live in `lib/elia/skills/` and do.

Adding or removing a tool of a built-in skill ripples past the skill: the APPR-7
table in `specs/tool-approval.md` must name every built-in tool with the
approval it declares, or `test/elia/tool_approval_test.exs` fails, and the tool
names a session is offered are pinned in `test/elia/agent_test.exs` and in the
skill's own test (`test/elia/skills/chats_test.exs` for `chats`).

## Showing a project's HTML

A file opened in the Files page can never run its own script: an HTML document's
raw view is served under `sandbox` with scripting off (EXPL-24, EXPL-30), which
deliberately keeps workspace script out of this app's origin. That is why a
project's built page — anything from Vite, and any single-file build with a
`<noscript>` note in it — shows "needs JavaScript" there, in every browser: it
is the response's policy, not the browser, and `<noscript>` renders whenever a
context has scripting disabled.

To look at a project's build, use the preview host (`specs/preview-host.md`,
`SERVE`): `ELIA_PREVIEW_HOST=<host>` serves one project's files at a hostname of
their own — `/` is the open project (`Elia.Projects.default/0`), `/<slug>/…` is
any project — over the app's own port and with no policy of its own. Behind the
Cloudflare tunnel one public hostname pointing at `http://localhost:7000` covers
every project, present and future. Unset, the feature is off and nothing
changes. The route reads no session and never serves the app, so it is exactly
as reachable as the app is.

## Listing chats

`Elia.Store.list/2` reads every saved chat (`all_entries/0`), keeps the ones a
`where:` function keeps, and only then takes the limit — so a limit caps what is
returned, not what is read, and a `where:` over a store of any size costs a read
per saved chat. It is a listing, not a query: `Elia.Store.entry/1` is the one that
reads a single chat (`listed/1` on its meta file, so the full text is not decoded
unless it is asked for). Whoever derives something over every chat — the
dashboard's cards (DASH-3), the header's active chats control (ACTIVE-2, ACTIVE-3)
— reads with a bound of its own (1000) and does it again on each activity event
it follows.

One project's chats are the ones `Elia.Projects.chats_of/1` keeps — the predicate
`Store.list/2`'s `where:` takes (PROJ-31, STORE-52) — and it is the predicate to use
rather than comparing a chat's `project_id` yourself: a chat with no `project_id` and
one whose project has been deleted both belong to Elia's own project (PROJ-9), which
`Elia.Projects.chat_project_id/2` also resolves a listed chat through. The three
`chats` tools list, read and search only the chat's own project's chats (HIST-11),
which is where a scoped search gets its candidates.

One project's chats are not readable from another's with these tools (HIST-11),
and that is what an *unjailed* shell call is for — the user's permission for it is
the whole boundary (ISOL-31, ISOL-32). `.elia/sessions/<id>.term` is one Erlang
term per chat (and `<id>.timing` beside it one JSON line per model request), so a
plain `elixir` script reads them with no app code and no server:
`:erlang.binary_to_term(File.read!(f))`, which needs `Map.get/2` rather than
`m[:content]` because a message is an `Elia.LLM.Message` *struct* and a struct has
no Access. The keys to know: `:project_id` (`.elia/projects.term` maps an id to a
name and folder), `:messages`, `:turn` (a turn still running), `:title`, `:done`,
`:parent_id`/`:task`, and each message's `:meta` (`:stopped`, `:interrupted`,
`:harness`). It is how a report of chats that "just stopped" in another project
was traced (`specs/stopped-turns.md`, LOOP-27).

What a chat's own records say *from inside a chat* is totals only: the
`chat_timings` tool (TIME-11..TIME-18) reports per chat the step count, the
model/tool/approval/answer/retry milliseconds and the tokens, and a per-step or
per-call view is deliberately outside it. A question about a single slow step —
or about which tool call ate the time — therefore needs the unjailed `elixir`
read above, because the `.timing` files are out of a jailed command's reach
(ISOL-6), or a spec change to TIME-13/TIME-15.

## Forking a chat

- A fork's history is copied from the original's *session snapshot* (`Agent.snapshot/1`), not from its file: the file lags a turn by up to `@save_interval`, and a chat resumed after a restart is not saved again until its next turn, so reading `.elia/sessions/<id>.term` would fork a history the chat is not showing (`specs/chat-forks.md`, FORK-2). Nothing else about a fork is special — it is an ordinary saved chat (`Elia.Fork`).
- FORK-3's message text reaches the fork's composer through the browser, not the server: the `fork` event pushes `chat:fork` (`%{id, draft}`) and then navigates, and the composer's colocated hook writes `localStorage["elia:draft:<id>"]` — the box's own draft (UI-89) — before the page follows the redirect. LiveView delivers a pushed event with the redirect (`events` on the `live_redirect` reply), so the write lands first; a test of it therefore needs a real browser (`test/elia_web/browser/chat_browser_test.exs`), and a LiveView test can only assert the push (`assert_push_event/3`).

## Measuring search cost

A search's cost is decided by the shape of an index entry, so measure it rather
than reason about it. `search_chats` cost the whole corpus per query term while
`Elia.Store.Index` kept a table of every chat's tokens: an absent term cost what a
present one did, which is what a scan looks like, and at 300 chats / 19 MB of text
a term was ~0.5 s, three terms ~1.8 s, the cold build ~3 s, and the index 189 MB of
ETS (600 chats / 37 MB: ~1.1 s a term, ~4.4 s, ~10 s). Now that an entry holds each
message's folded text and `Index.term/1` searches it with one compiled pattern,
the same corpus measures ~11-17 ms a term, ~90 ms for three, ~0.8 s cold, 1.1 MB of
table plus 20 MB of off-heap text.

To re-measure: in a chat's own worktree, save chats with `Elia.Store.save/3` against
a `:runtime_root` of your own under `System.tmp_dir!()`, then time
`Elia.Store.Index.refresh/1`, `Index.term/1` and the `search_chats` run of
`Elia.Skills.Chats.tools()`. Run it with `mix run --no-start`: plain `mix run` starts
the app and binds the endpoint port the live server already holds, and the script
must then start what it needs itself — `:telemetry`, `Elia.Store.Cache` and
`Elia.Store.Index` by hand, since without the last two the cache never hits and a
warm search decodes every chat again. Count the index's memory as
`:ets.info(table, :memory)` *plus* `:erlang.memory(:binary)`: a binary over 64 bytes
lives off-heap and is only referenced by the table, so the table's own figure can
look tiny while the text it holds is the much larger number beside it.

## Reaching the running server

`bin/serve` starts the dev server as a named node (`elixir --sname elia -S mix
phx.server`), so an *unjailed* chat can call the app's own API in the running
server instead of writing its files behind its back. The node is
`elia@<short hostname>` (`:net_adm.names/0` names it, `hostname -s` gives the
host), and a throwaway node reaches it with no cookie of its own:

    elixir --sname "eliactl$RANDOM" -e ':rpc.call(:"elia@bee", Code, :eval_string, [code], 120_000)'

What this is for is the bookkeeping the harness's own tools don't reach: marking
a chat done from another chat. `mark_done` touches only the chat it runs in, and
a bulk action is out of scope (`specs/chat-done.md`) — but `Elia.Agent.set_done/2`
does any chat, and it is exactly what that chat's own done control calls. Three
things to know:

- `set_done/2` needs a live session, so `Elia.Agent.ensure_started/1` first.
  Starting one *resumes* a turn the chat's file records (RESUME-2), so read
  `Elia.Store.load_turn/1` before starting anything, and terminate the session
  again afterwards (`DynamicSupervisor.terminate_child/2`) so the tree is left
  as it was.
- A chat with no messages saves no flag (SESS-14, SESS-35), so an empty "New
  chat" can't be marked done. Neither can a file the store reads as a chat with
  no history (STORE-48) — one holding `Elia.LLM.Message` structs from before
  that module was renamed, say: those are listed as open "New chat" rows.
- Never edit `.elia/sessions/*.term` by hand: a chat's file is written from its
  session's state, so that chat's next save takes the edit off again.

Two things that job got wrong once: `list_chats` shows only a page (the newest
100) where the store held 338 chats, so the number to trust is the header's active
chats count (`EliaWeb.ActiveChats`, ACTIVE-3) or `Elia.Store.list/2` itself, never
a listing's page; and an id transcribed from a dump by hand can be a typo, which
marks nothing and says nothing — `ensure_started/1` starts a session for a chat
with no file and `set_done/2` then has nothing to save. Mark the ids read out of
`Elia.Store.list/2` inside the server rather than ids typed into a command.

### Marking a chat done re-dates it, so the list jumps

`Elia.Store.save/3` writes `created_at: created_at(id) || now`, and `created_at/1`
is nil when the store can't read a chat's file — so a chat whose file it reads as
"a chat with no history" (STORE-48) gets *today* as its creation date the moment
anything saves it. The chat list sorts by `created_at` and shows its relative time
(`lib/elia_web/chat_list.ex`, `Elia.Store.all_entries/0`), so marking 50 such chats
done put all 50 at the top as "just now". `updated_at` is bumped too and no screen
reads it. Repair the dates, don't edit the files: assemble each one from the
sources that survived — a message's `meta.at`, the chat's `.timing` file, a
checkpoint commit (`git log --all`, "before agent turn <chat id>-<n>", which is
how the old sub-task chats are dated) and the mtime of `.elia/worktrees/<id>` —
then write it with `Elia.Store.update/2`, which keeps the rest of the file
(STORE-43). A chat whose file was never written has no `created_at` to lose.
`Enum.min/max` on `DateTime` structs is not chronological (struct term order), so
compare with `DateTime.to_unix/2`.
