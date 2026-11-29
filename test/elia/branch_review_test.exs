defmodule Elia.BranchReviewTest do
  # REVIEW-1 to REVIEW-6: the review a branch gets before it merges is an
  # instruction a chat carries rather than a harness gate
  # (`specs/branch-review.md`), so what there is to test is that the instruction
  # is where a chat reads it: the bullet in `AGENTS.md`, which every chat's
  # prompt carries (SKILL-10), and the process in `docs/agents/harness.md`, the
  # doc the "Read before you…" table gives a chat about to merge. The worktree
  # recipe is pinned the same way in `test/elia/self_modification_test.exs`.
  use ExUnit.Case, async: true

  @agents "AGENTS.md"
  @process "docs/agents/harness.md"

  test "AGENTS.md asks for the review before the merge, and for the user's answer" do
    agents = File.read!(@agents)

    # REVIEW-1: the branch is reviewed by a sub-task briefed with the branch and
    # the trunk, on a model other than the one that wrote the code, and the
    # merge waits for it.
    assert agents =~ "merges into the trunk it is reviewed by a sub-task"
    assert agents =~ "its brief names the branch and the trunk"
    assert agents =~ "a model other than the one you wrote the code with"
    assert agents =~ "specs/branch-review.md"

    # REVIEW-2: the review reads and reports; it changes nothing.
    assert agents =~ "The review reads and reports: it fixes nothing"

    # REVIEW-3: the findings and the merge go to the user together, and what
    # they answer is what merges.
    assert agents =~ "put its findings and the merge itself to the user with `ask_user`"
    assert agents =~ "merge when they say to, not before"

    # REVIEW-4: a commit after the review is a tip nobody has read.
    assert agents =~ "A commit on the branch after its review"
    assert agents =~ "so review again"
  end

  test "the doc the bullet points at states what a review reads and hands back" do
    process = File.read!(@process)

    # REVIEW-2: the diff, the specs it touches and the tests those specs name —
    # and nothing in the tree is touched by the review itself.
    assert process =~ "the diff from the trunk to the branch's tip"
    assert process =~ "the specs that diff touches and the tests those specs name"
    assert process =~ "change nothing"

    # REVIEW-5: a review under way is waited for rather than replaced.
    assert process =~ "a review already under way is waited for"

    # REVIEW-3: the user decides on the reviewer's own words, in one question.
    assert process =~ "one `ask_user`"
    assert process =~ "the review is a gate the *user* holds"

    # REVIEW-4: the chat's own fix of what a review found is a new revision.
    assert process =~ "your fix of what it found included"

    # REVIEW-6: the review settles nothing of its own.
    assert process =~ "a review is advice"
  end
end
