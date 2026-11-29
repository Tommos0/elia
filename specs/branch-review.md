# Branch reviews

Status: Implemented

A chat in Elia's own project lands a change by merging its worktree's branch
into the trunk (DEPLOY-13, DEPLOY-28). This feature is the look that branch gets
before it lands. It is an instruction a chat carries — the bullet in `AGENTS.md`
with the process beside it in `docs/agents/harness.md` — rather than a harness
gate: the merge stays the chat's own `git` step (DEPLOY-13), and the review is
what the chat does before it takes that step. The change is read with fresh eyes,
on a model that did not write it, and the user — not the reviewer — decides
whether it lands.

## Requirements

- **REVIEW-1** A branch of Elia's own project is reviewed before it merges into
  the trunk, and the merge waits for that review: the chat starts a review of
  the branch as a sub-task (SUBTASK-2) whose brief names the branch and the
  trunk, on a model other than the one the chat wrote the code with where the
  provider offers one (SUBTASK-6).

- **REVIEW-2** A review reads the diff from the trunk to the branch's tip, the
  specs that diff touches and the tests those specs name, and changes nothing:
  it edits no file, commits nothing and merges nothing.

- **REVIEW-3** A review's findings are its last message (SUBTASK-9), and the
  chat that started the review puts them, with the merge they are about, to the
  user (`ask_user`, ASK-1), whose answer decides it: the branch merges when the
  user says to and not before.

- **REVIEW-4** A commit on the branch after its review is a revision no review
  has read, so the revision about to land is reviewed again before it merges,
  the chat's own fix of what a review found included.

- **REVIEW-5** A review already under way is waited for (`await_task`,
  SUBTASK-27) rather than started a second time, and the merge waits for it.

- **REVIEW-6** A review reports and settles nothing: what it found is fixed by
  the chat or merged as it stands, either way by the user's decision (REVIEW-3).

## Out of scope

- A merge the harness makes, and a review the harness enforces: the review is an
  instruction and the merge is the chat's own step (DEPLOY-13). An earlier draft
  of this spec had a merge tool that gated a branch; it was dropped.
- The reviewer's model as a chat setting (CSET, STORE): the instruction names
  the model at the spawn (SUBTASK-2, REVIEW-1).
- Fixing what a review found (REVIEW-2, REVIEW-6), and any review of the trunk
  rather than of a branch about to land.
- A review of a branch in another project: that project's tree lands work its
  own way (PROJ-12).
- Gating a deploy: the suite gates that (DEPLOY-19).

## Implementation

- `AGENTS.md` — the bullet a chat carries: a review before the merge, and the
  merge once the user has said to.
- `docs/agents/harness.md` — the process that bullet points at: what a review
  is told to read, and what the chat does with what it found.

## Tests

- `test/elia/branch_review_test.exs` (the instruction `AGENTS.md` carries and
  the process the doc beside it states — REVIEW-1 to REVIEW-6).
