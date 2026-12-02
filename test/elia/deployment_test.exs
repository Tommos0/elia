defmodule Elia.DeploymentTest do
  use Elia.DeployCase

  alias Elia.{Deploy, LiveTree, Projects, Workspace}
  alias Elia.Deploy.Runner

  # A test that runs the deploy's own front-end step for real skips where npm is
  # missing (DEPLOY-19), as the jail's tests skip where bubblewrap is.
  @npm_skip if(System.find_executable("npm"), do: false, else: "npm is not installed")

  # ISOL-30: the harness's own git runs no hook and no monitor the repository
  # names — the deploy's merge, its status and its reset — while plain git in
  # the same tree runs all of them. A chat's own worktree is the chat's git, not
  # the harness's (DEPLOY-28). The suite runs unjailed, so nothing but the flags
  # keeps them from running.
  test "the harness's own git runs no hook and no fsmonitor (ISOL-30)", %{tree: tree} do
    dir = Path.join(System.tmp_dir!(), "elia-isol30-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    marker = Path.join(dir, "ran")
    plant_git_code(tree, marker)

    # The control: plain git runs what was planted.
    {_, 0} = git(tree, ["status", "--porcelain"])
    {_, 0} = git(tree, ["checkout", "-q", "live"])
    assert "fsmonitor" in ran(marker) and "post-checkout" in ran(marker)
    File.rm!(marker)

    # The chat's own work and fast-forward run plain git — the chat's git, which
    # runs what the repository names and is not the harness's (ISOL-30,
    # DEPLOY-28) — so the marker is cleared after them, and what matters is what
    # the harness runs afterwards.
    {_id, path} = new_worktree()
    work_on_trunk(path)
    assert "post-checkout" in ran(marker)
    File.rm(marker)

    assert {:ok, _message} = deploy_untested()
    assert ran(marker) == []
  end

  ## Requirements

  # DEPLOY-2, PROJ-13, WS-4
  test "the live tree is the runtime root and holds Elia's data", %{tree: tree} do
    assert Workspace.runtime_root() == tree
    assert Workspace.data_dir() == Path.join(tree, ".elia")

    # The default is Elia's root: `config :elia, :workspace`, else where the
    # server was started from.
    Application.delete_env(:elia, :runtime_root)
    assert Workspace.runtime_root() == Workspace.root()
  end

  # DEPLOY-12: the live reload watches the live tree's own static assets only,
  # never a chat's worktree: the checked-out copies there would reload the
  # browser while it navigates to a new chat, undoing the navigation.
  test "static reload patterns ignore chat worktrees", %{tree: tree} do
    [pattern] = Deploy.static_reload_patterns()

    assert Regex.match?(pattern, Path.join(tree, "priv/static/images/logo.svg"))
    assert Regex.match?(pattern, Path.join(tree, "priv/static/assets/app.js"))

    # A worktree's copies of those assets (DEPLOY-28) are not a live-tree change.
    refute Regex.match?(
             pattern,
             Path.join(tree, "tmp/worktrees/abc/priv/static/images/logo.svg")
           )

    refute Regex.match?(pattern, Path.join(tree, "tmp/worktrees/abc/priv/static/sw.js"))

    # User uploads never reload the browser, as before.
    refute Regex.match?(pattern, Path.join(tree, "priv/static/uploads/pic.png"))
  end

  # DEPLOY-3, PROJ-3, DEPLOY-1: Elia's own project's folder is the live tree, and
  # a chat in it works there — the harness makes no worktree and no branch for a
  # chat, so every chat's workspace is the folder (DEPLOY-9, DEPLOY-28).
  test "Elia's own project's folder is the live tree, and its chats work in it", %{
    tree: tree
  } do
    assert Projects.harness().folder == tree

    # A chat's session resolves its workspace root to the folder, and nothing was
    # made for it: no worktree, no branch (DEPLOY-1, DEPLOY-28).
    id = chat()
    assert session_workspace(id) == tree
    refute File.dir?(Path.join([tree, "tmp", "worktrees"]))
    refute File.dir?(Path.join([tree, ".elia", "worktrees", id]))
    assert {_, 1} = git(tree, ["rev-parse", "--verify", "--quiet", "refs/heads/chat/#{id}"])
  end

  # DEPLOY-3, PROJ-12, PROJ-14
  test "a chat in another project works in its folder, with no worktree" do
    folder = Path.join(System.tmp_dir!(), "elia-project-#{System.unique_integer([:positive])}")
    File.mkdir_p!(folder)
    on_exit(fn -> File.rm_rf!(folder) end)

    id = chat(%{id: "other", name: "Other", folder: folder, harness?: false})
    assert session_workspace(id) == folder
    assert File.ls!(folder) == []

    # So does a chat in Elia's own project in a tree that isn't set up for
    # deployment: there is no branch to fork from any more (DEPLOY-14).
    other_live = Path.join(System.tmp_dir!(), "elia-plain-#{System.unique_integer([:positive])}")
    File.mkdir_p!(other_live)
    on_exit(fn -> File.rm_rf!(other_live) end)
    Application.put_env(:elia, :runtime_root, other_live)

    id = chat()
    assert session_workspace(id) == other_live
    assert File.ls!(other_live) == []
  end

  # DEPLOY-13: a chat merges its own branch into the trunk, so the next chat to
  # start works on top of it.
  test "the trunk carries the work a chat has merged into it", %{tree: tree} do
    {_first, first} = new_worktree()
    file = work_on_trunk(first)

    {_second, second} = new_worktree()

    assert head(second) == trunk(tree)
    assert File.exists?(Path.join(second, file))
    refute File.exists?(Path.join(tree, file))
  end

  # DEPLOY-5, DEPLOY-13
  test "a deploy fast-forwards live to the trunk once the tests pass", %{tree: tree} do
    {_id, path} = new_worktree()
    file = work_on_trunk(path)

    before = head(tree)
    assert {:ok, %{pending: 1}} = Deploy.status()
    assert {:ok, message} = Deploy.deploy()

    assert message =~ "merged into live"
    assert head(tree) != before
    assert head(tree) == trunk(tree)
    # The code is in the live tree now, and the running app is unchanged until a
    # deploy loads it (DEPLOY-8).
    assert File.exists?(Path.join(tree, file))
  end

  # DEPLOY-18: a dependency a chat added lives in the `deps` of the worktree it
  # made itself (DEPLOY-29), so the deploy fetches the merged trunk's
  # dependencies in the live tree before its suite runs — and a fetch that fails
  # is a deploy failure that rolls `live` back, like a failing suite.
  test "a deploy fetches the trunk's dependencies before its suite (DEPLOY-18)", %{
    tree: tree
  } do
    {_id, path} = new_worktree()

    # A `mix.exs` the fetch can't load, merged into the trunk the way a chat's
    # work is: `mix deps.get` fails, so the deploy stops before the suite.
    File.write!(Path.join(path, "mix.exs"), "defmodule Broken do\n")
    commit(path, "a mix.exs that can't be loaded")
    LiveTree.push_to_trunk(path)

    before = head(tree)
    assert {:error, message} = Deploy.deploy()

    assert message =~ "Could not fetch the trunk's dependencies"
    # Nothing is deployed: `live` is where it was (DEPLOY-5).
    assert head(tree) == before
    assert branch(tree) == "live"
  end

  # DEPLOY-19: the tree's front end is made current once the suite has passed,
  # before anything loads the tree, and the deploy says so — what a browser loads
  # is what the tree it just deployed says, rather than a bundle from before the
  # change.
  test "a deploy rebuilds the live tree's front end before it loads it (DEPLOY-19)", %{
    tree: tree
  } do
    running_server()
    rebuilt_front_end(self())

    {_id, path} = new_worktree()
    work_on_trunk(path)

    assert {:ok, message} = hot_reload_untested()
    assert message =~ "front end was rebuilt"

    # The order the deploy's own steps ran in: the front end, then the load.
    assert [{:front_end, ^tree}, :loaded] = deploy_steps()
  end

  # DEPLOY-19: nothing is rebuilt when the deploy never reaches that step — a
  # failed suite already means nothing is deployed (DEPLOY-5, HOT-4).
  test "a deploy whose suite fails rebuilds no front end (DEPLOY-19)" do
    running_server()
    rebuilt_front_end(self())

    {_id, path} = new_worktree()

    File.write!(Path.join(path, "test/broken_test.exs"), """
    defmodule BrokenTest do
      use ExUnit.Case

      test "fails" do
        assert false
      end
    end
    """)

    commit(path, "broken")
    LiveTree.push_to_trunk(path)

    assert {:tests_failed, _output} = Deploy.hot_reload()
    assert deploy_steps() == []
  end

  # DEPLOY-19: a front end that can't be built is a deploy failure like a failing
  # suite: `live` is rolled back to where it was, and nothing is loaded.
  test "a front end that can't be built deploys nothing (DEPLOY-19)", %{tree: tree} do
    running_server()
    stub_front_end(fn _root -> {:error, "npm install exited with 1"} end)

    {_id, path} = new_worktree()
    work_on_trunk(path)

    live = head(tree)
    assert {:error, message} = hot_reload_untested()

    assert message =~ "Could not build the live tree's front end (DEPLOY-19)"
    assert message =~ "npm install exited with 1"
    assert head(tree) == live
    assert branch(tree) == "live"
    assert deploy_steps() == []
  end

  # DEPLOY-19: a tree with no front end has nothing to install and nothing to
  # build, and its deploy says nothing about one.
  test "a live tree with no front end is deployed without building one (DEPLOY-19)", %{
    tree: tree
  } do
    refute File.exists?(Path.join(tree, "assets/package.json"))

    {_id, path} = new_worktree()
    work_on_trunk(path)

    assert {:ok, message} = deploy_untested()
    refute message =~ "front end"
  end

  # DEPLOY-19: the real step runs in the live tree, and the command that fails is
  # the one the error names — here a `package.json` npm can't read, so nothing is
  # installed and nothing is deployed.
  test "a front end whose Node packages can't be installed fails the deploy (DEPLOY-19)", %{
    tree: tree
  } do
    {_id, path} = new_worktree()

    File.mkdir_p!(Path.join(path, "assets"))
    File.write!(Path.join(path, "assets/package.json"), "{ not json\n")
    commit(path, "a front end whose packages can't be installed")
    LiveTree.push_to_trunk(path)

    live = head(tree)
    assert {:error, message} = deploy_untested()

    assert message =~ "Could not build the live tree's front end (DEPLOY-19)"
    assert message =~ "npm install --prefix assets --no-audit --no-fund exited with 1"
    assert head(tree) == live
    assert branch(tree) == "live"
  end

  # DEPLOY-19: the install is the step before the build, and the one that fails
  # is the one reported. The tree has no `assets.build` to run, which is what a
  # tree whose assets can't be built looks like to the deploy.
  @tag skip: @npm_skip
  test "a front end whose assets can't be built fails the deploy (DEPLOY-19)", %{tree: tree} do
    {_id, path} = new_worktree()

    File.mkdir_p!(Path.join(path, "assets"))
    File.write!(Path.join(path, "assets/package.json"), ~s({"name": "tmp", "private": true}\n))
    commit(path, "a front end with nothing to build it")
    LiveTree.push_to_trunk(path)

    live = head(tree)
    assert {:error, message} = deploy_untested()

    assert message =~ "Could not build the live tree's front end (DEPLOY-19)"
    assert message =~ "mix assets.build exited with"
    assert head(tree) == live
    assert branch(tree) == "live"
  end

  # DEPLOY-5: nothing to do when the trunk is already deployed.
  test "there is nothing to deploy when live is already the trunk", %{tree: tree} do
    assert {:ok, %{pending: 0}} = Deploy.status()

    live = head(tree)
    assert {:ok, message} = Deploy.deploy()
    assert message =~ "Nothing to deploy"
    assert head(tree) == live
  end

  # DEPLOY-20, DEPLOY-19: with nothing to merge no suite runs (DEPLOY-5), but the
  # live tree's front end is still made current before the load — what a deploy
  # loads is what the tree it loads builds — and the deploy says it rebuilt it.
  test "a deploy with nothing to merge still rebuilds the live tree's front end (DEPLOY-20)",
       %{tree: tree} do
    running_server()
    rebuilt_front_end(self())

    assert {:ok, %{pending: 0}} = Deploy.status()
    assert {:ok, message} = Deploy.hot_reload()

    assert message =~ "Nothing to deploy"
    assert message =~ "front end was rebuilt"

    # The front end first, then the load: the order DEPLOY-19 and DEPLOY-20 ask
    # for.
    assert [{:front_end, ^tree}, :loaded] = deploy_steps()
  end

  # DEPLOY-20: a front end that can't be built fails a deploy with nothing to
  # merge the way it fails one that merged (DEPLOY-19): nothing is loaded.
  test "a front end that can't be built deploys nothing when there is nothing to merge (DEPLOY-20)",
       %{tree: tree} do
    running_server()
    stub_front_end(fn _root -> {:error, "npm install exited with 1"} end)

    live = head(tree)
    assert {:error, message} = Deploy.hot_reload()

    assert message =~ "Could not build the live tree's front end (DEPLOY-19)"
    assert message =~ "npm install exited with 1"
    assert head(tree) == live
    assert branch(tree) == "live"
    assert deploy_steps() == []
  end

  # DEPLOY-17: what the app has loaded is recorded, so a deploy that merged and
  # never reached the load is reported rather than looking up to date.
  test "a merge that never loaded is reported", %{tree: tree} do
    running_server()
    {_id, path} = new_worktree()
    work_on_trunk(path)

    # Nothing recorded yet: what the app runs is unknown, not "behind".
    assert {:ok, %{behind?: false, loaded: nil}} = Deploy.status()

    # A deploy that loads records the revision it loaded.
    assert {:ok, _message} = hot_reload_untested()
    assert {:ok, %{behind?: false, loaded: loaded}} = Deploy.status()
    assert loaded == head(tree)

    # Another change merges into the live tree and the load never happens — a
    # deploy interrupted between the merge and the load (DEPLOY-15).
    work_on_trunk(path)
    assert {:ok, _message} = deploy_untested()

    assert {:ok, %{behind?: true, pending: 0, loaded: ^loaded, live: live}} = Deploy.status()
    assert live != loaded
    assert live == head(tree)

    # DEPLOY-6: hot reload with nothing to deploy still loads, which is the
    # recovery, and it records what it loaded.
    assert {:ok, message} = Deploy.hot_reload()
    assert message =~ "Nothing to deploy"
    assert message =~ "Recompiled and reloaded"
    assert {:ok, %{behind?: false, loaded: ^live}} = Deploy.status()
  end

  # DEPLOY-36: the server's own start in the live tree records the revision it
  # comes up on — it runs what the tree has checked out — so a `live` no deploy
  # loaded, and a tree the app has never run before, are not read as an older
  # revision than the app is running.
  test "the app's own start records the revision it came up on (DEPLOY-36)", %{tree: tree} do
    running = head(tree)

    # A tree the app has never run before: nothing recorded yet (DEPLOY-17).
    assert Deploy.loaded_revision() == nil
    assert Deploy.loaded_revisions() == []

    boot_server()

    # What it came up on is the tree's own checkout, recorded as the restart a
    # boot is (DEPLOY-25).
    assert :ok = await_boot(running)
    assert [%{sha: ^running, at: at, by: :deploy, mode: :restart}] = Deploy.loaded_revisions()

    assert {:ok, %{loaded: ^running, live: ^running, behind?: false}} = Deploy.status()

    # `live` moves with no deploy at all — the trunk merged into it by hand —
    # while the app goes on running the revision the last boot came up on, which
    # is what the section reads as behind (DEPLOY-17, CONF-19).
    {_id, path} = new_worktree()
    work_on_trunk(path)
    assert {_, 0} = git(tree, ["merge", "--ff-only", "master"])
    moved = head(tree)
    assert moved != running

    assert {:ok, %{loaded: ^running, live: ^moved, behind?: true}} = Deploy.status()

    # The server comes back on it — a restart by hand, or a crash `bin/serve`
    # brought back (RESTART-1) — and the boot records the revision it is running
    # now, keeping the one it ran before it (DEPLOY-25).
    boot_server()

    assert :ok = await_boot(moved)

    assert [%{sha: ^moved, by: :deploy, mode: :restart}, %{sha: ^running, at: ^at}] =
             Deploy.loaded_revisions()

    assert {:ok, %{loaded: ^moved, live: ^moved, behind?: false}} = Deploy.status()

    # A tree that isn't set up for deployment is left alone and the boot does not
    # fail on it (DEPLOY-14): this is the call the runner's own start makes.
    plain = Path.join(System.tmp_dir!(), "elia-boot-#{System.unique_integer([:positive])}")
    File.mkdir_p!(plain)
    on_exit(fn -> File.rm_rf!(plain) end)

    assert Deploy.record_boot(plain) == :ok
    assert Deploy.loaded_revision(plain) == nil
    assert Deploy.loaded_revisions(plain) == []
  end

  # DEPLOY-5, DEPLOY-8, HOT-3, HOT-4
  test "failing tests merge nothing, so the live tree is unaffected", %{tree: tree} do
    {_id, path} = new_worktree()

    File.write!(Path.join(path, "test/broken_test.exs"), """
    defmodule BrokenTest do
      use ExUnit.Case

      test "fails" do
        assert false
      end
    end
    """)

    commit(path, "broken")
    LiveTree.push_to_trunk(path)

    live = head(tree)
    assert {:tests_failed, output} = Deploy.deploy()
    assert output =~ "1 failure"
    assert head(tree) == live
    refute File.exists?(Path.join(tree, "test/broken_test.exs"))
  end

  # DEPLOY-5, DEPLOY-37: uncommitted changes in the live tree are not a refusal
  # — the tree is also where a chat works — so they are put aside in the stash
  # and the deploy goes on in the tree as committed.
  test "a deploy puts uncommitted changes aside and goes on (DEPLOY-37)", %{tree: tree} do
    {_id, path} = new_worktree()
    work_on_trunk(path)

    # A tracked file edited by hand, and a file nobody ever added.
    File.write!(
      Path.join(tree, "lib/deploy_tmp.ex"),
      "defmodule DeployTmp do\n  # hand edited\nend\n"
    )

    File.write!(Path.join(tree, "lib/hand_edited.ex"), "defmodule HandEdited do\nend\n")

    assert {:ok, message} = deploy_untested()
    assert message =~ "put aside in the stash"
    assert message =~ "git stash pop"

    # The deploy went on and the tree it tested was the tree as committed: the
    # trunk is deployed and neither change is in it any more.
    assert head(tree) == trunk(tree)
    refute File.exists?(Path.join(tree, "lib/hand_edited.ex"))
    refute File.read!(Path.join(tree, "lib/deploy_tmp.ex")) =~ "hand edited"

    # A tree that was already clean stashes nothing and says nothing about it.
    assert {:ok, clean} = Deploy.deploy()
    refute clean =~ "stash"

    # Nothing was discarded: the untracked file comes back with the rest.
    assert LiveTree.git!(tree, ["stash", "list"]) =~ "elia deploy"
    LiveTree.git!(tree, ["stash", "pop"])
    assert File.exists?(Path.join(tree, "lib/hand_edited.ex"))
    assert File.read!(Path.join(tree, "lib/deploy_tmp.ex")) =~ "hand edited"
  end

  # DEPLOY-14: the one-time setup a live tree needs before anything can be
  # deployed from it.
  test "a live tree is set up for deployment with a trunk at or ahead of live" do
    assert Deploy.deployable() == :ok

    # Not a repository at all.
    plain = Path.join(System.tmp_dir!(), "elia-plain-#{System.unique_integer([:positive])}")
    File.mkdir_p!(plain)
    on_exit(fn -> File.rm_rf!(plain) end)
    Application.put_env(:elia, :runtime_root, plain)

    assert {:error, message} = Deploy.deployable()
    assert message =~ "not on the branch live"
    assert {:error, _} = Deploy.status()
    refute Deploy.deployable?()

    # On `live`, but with no trunk.
    no_trunk = LiveTree.create()
    on_exit(fn -> LiveTree.remove(no_trunk) end)
    LiveTree.git!(no_trunk, ["branch", "-D", LiveTree.trunk()])
    Application.put_env(:elia, :runtime_root, no_trunk)

    assert {:error, message} = Deploy.deployable()
    assert message =~ "no master branch"

    # The trunk is behind `live`.
    behind = LiveTree.create()
    on_exit(fn -> LiveTree.remove(behind) end)
    File.write!(Path.join(behind, "lib/extra.ex"), "defmodule Extra do\nend\n")
    LiveTree.commit(behind, "live moved on")
    Application.put_env(:elia, :runtime_root, behind)

    assert {:error, message} = Deploy.deployable()
    assert message =~ "git branch -f master live"
    assert {:error, ^message} = Deploy.deploy()
  end

  # DEPLOY-5, DEPLOY-14
  test "merging the trunk into live is fast-forward only" do
    tree = LiveTree.create()
    on_exit(fn -> LiveTree.remove(tree) end)
    Application.put_env(:elia, :runtime_root, tree)

    {_id, path} = new_worktree()
    work_on_trunk(path)

    # The live tree moves on by hand, so `live` and the trunk have diverged.
    File.write!(Path.join(tree, "lib/other.ex"), "defmodule Other do\nend\n")
    commit(tree, "committed straight on live")

    assert {:error, message} = Deploy.merge()
    assert message =~ "fast-forward only"
    assert {:error, _} = Deploy.deployable()
    assert {:error, _} = Deploy.deploy()
  end

  # DEPLOY-38: `git merge --ff-only` writes the index and the working files
  # before it moves the branch, so a merge git cannot finish leaves changes
  # nobody made — the lock it could not take stops it exactly there (DEPLOY-39)
  # — and every later deploy would be refused for them (DEPLOY-5). The merge
  # that failed puts the tree back, so what it leaves is what it found.
  test "a merge that fails leaves the live tree as it found it (DEPLOY-38)", %{tree: tree} do
    {_id, path} = new_worktree()
    file = work_on_trunk(path)
    live = head(tree)

    # The lock a killed git process leaves behind (DEPLOY-39).
    File.write!(Path.join([tree, ".git", "HEAD.lock"]), "")

    assert {:error, message} = Deploy.merge()
    assert message =~ "Nothing was merged"

    assert head(tree) == live
    assert {output, 0} = git(tree, ["status", "--porcelain"])
    assert output == ""
    refute File.exists?(Path.join(tree, file))
  end

  # DEPLOY-39: git's refusal to take a lock is reported as what it is, with the
  # file to remove, rather than as a trunk that is not ahead of `live`
  # (DEPLOY-14) — and once the lock is gone the deploy goes through.
  test "a merge that fails on a lock names it, and the deploy goes through after (DEPLOY-39)",
       %{tree: tree} do
    {_id, path} = new_worktree()
    work_on_trunk(path)

    lock = Path.join([tree, ".git", "HEAD.lock"])
    File.write!(lock, "")

    assert {:error, message} = Deploy.merge()
    assert message =~ lock
    assert message =~ "remove #{lock}"
    refute message =~ "fast-forward only"

    File.rm!(lock)
    assert {:ok, _message} = deploy_untested()
    assert head(tree) == trunk(tree)
  end

  # DEPLOY-46: the locks a killed git process leaves behind, cleared without a
  # shell — the ones git takes at the top of the git directory and under
  # `refs/`, and only when nothing holds them and they are not fresh.
  test "clear_locks/1 removes the locks a killed git process left (DEPLOY-46)",
       %{tree: tree} do
    git_dir = Path.join(tree, ".git")
    stale = System.os_time(:second) - 120

    head_lock = Path.join(git_dir, "HEAD.lock")
    reflog_lock = Path.join([git_dir, "logs", "HEAD.lock"])
    ref_lock = Path.join([git_dir, "refs", "elia", "snapshots", "1-ab.lock"])

    File.mkdir_p!(Path.dirname(ref_lock))

    for lock <- [head_lock, reflog_lock, ref_lock] do
      File.write!(lock, "")
      File.touch!(lock, stale)
    end

    assert {:ok, %{removed: removed, kept: []}} = Deploy.clear_locks(tree)

    assert removed == [
             ".git/HEAD.lock",
             ".git/logs/HEAD.lock",
             ".git/refs/elia/snapshots/1-ab.lock"
           ]

    refute File.exists?(head_lock)
    refute File.exists?(reflog_lock)
    refute File.exists?(ref_lock)
  end

  # DEPLOY-46: nothing to clear is reported as such, not as a failure.
  test "clear_locks/1 reports a tree with no locks (DEPLOY-46)", %{tree: tree} do
    assert {:ok, %{removed: [], kept: []}} = Deploy.clear_locks(tree)
  end

  # DEPLOY-46: a lock a process is holding and one taken a moment ago are a
  # command's own, not a killed process's leftover, so they are left where they
  # are and reported with which of the two they were.
  test "clear_locks/1 leaves a held lock and a fresh one (DEPLOY-46)", %{tree: tree} do
    git_dir = Path.join(tree, ".git")

    held = Path.join(git_dir, "index.lock")
    fresh = Path.join(git_dir, "HEAD.lock")

    File.write!(held, "")
    File.write!(fresh, "")
    # Old enough to clear, but this process has it open.
    File.touch!(held, System.os_time(:second) - 120)

    {:ok, handle} = File.open(held, [:read, :write])

    try do
      assert {:ok, %{removed: [], kept: kept}} = Deploy.clear_locks(tree)
      assert kept == [{".git/HEAD.lock", :fresh}, {".git/index.lock", :held}]
    after
      File.close(handle)
    end

    assert File.exists?(held)
    assert File.exists?(fresh)
  end

  # DEPLOY-46: a chat's worktree is its own (DEPLOY-28), so the lock in its git
  # directory is not the live tree's to clear.
  test "clear_locks/1 leaves a linked worktree's lock alone (DEPLOY-46)", %{tree: tree} do
    {id, _path} = new_worktree()

    lock = Path.join([tree, ".git", "worktrees", id, "HEAD.lock"])
    File.mkdir_p!(Path.dirname(lock))
    File.write!(lock, "")
    File.touch!(lock, System.os_time(:second) - 120)

    assert {:ok, %{removed: [], kept: []}} = Deploy.clear_locks(tree)
    assert File.exists?(lock)
  end

  # DEPLOY-46: a folder that is no git repository has no locks to clear, and
  # says so rather than raising.
  test "clear_locks/1 refuses a folder that is no git repository (DEPLOY-46)" do
    dir = Path.join(System.tmp_dir!(), "elia-no-git-1186")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    assert {:error, message} = Deploy.clear_locks(dir)
    assert message =~ "no git directory"
  end

  ## Helpers

  # ISOL-30: a `post-checkout` and a `post-merge` hook and a filesystem monitor
  # in the live tree's git directory, each appending its name to `marker` when
  # git runs it. The monitor lives outside the git directory, where
  # `core.fsmonitor` names it.
  defp plant_git_code(tree, marker) do
    for hook <- ~w(post-checkout post-merge) do
      path = Path.join([tree, ".git", "hooks", hook])
      File.write!(path, "#!/bin/sh\necho #{hook} >> '#{marker}'\n")
      File.chmod!(path, 0o755)
    end

    monitor = Path.join(Path.dirname(marker), "fsmonitor.sh")
    File.write!(monitor, "#!/bin/sh\necho fsmonitor >> '#{marker}'\nexit 1\n")
    File.chmod!(monitor, 0o755)
    {_, 0} = git(tree, ["config", "core.fsmonitor", monitor])
  end

  defp ran(marker),
    do: if(File.exists?(marker), do: marker |> File.read!() |> String.split(), else: [])

  # DEPLOY-36: the server coming up — the application starts the runner, and
  # what runs at that start is what records the revision the tree has checked
  # out. The runner dying and its supervisor starting it again is that start.
  defp boot_server do
    pid = Process.whereis(Runner)
    ref = Process.monitor(pid)
    :ok = Supervisor.terminate_child(Elia.Supervisor, Runner)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    {:ok, _pid} = Supervisor.restart_child(Elia.Supervisor, Runner)
    :ok
  end

  # A boot records its revision as the runner's own start continues, rather than
  # in the supervisor's start (DEPLOY-36), so a test waits for the revision it is
  # waiting for — the way it waits for a deploy's own events — instead of reading
  # the record the moment the start returns.
  defp await_boot(sha, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout

    if await_revision(sha, deadline) do
      :ok
    else
      flunk("the boot never recorded #{String.slice(sha, 0, 7)}")
    end
  end

  defp await_revision(sha, deadline) do
    cond do
      Deploy.loaded_revision() == sha ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(20)
        await_revision(sha, deadline)
    end
  end

  # The deploy's front-end step (DEPLOY-19), replaced for a test the way `load:`
  # and `stop:` are: the real one installs the trunk's Node packages and builds
  # the live tree's assets, which a test doesn't run in its throwaway tree.
  defp stub_front_end(fun) do
    deploy = Application.get_env(:elia, Elia.Deploy, [])
    Application.put_env(:elia, Elia.Deploy, Keyword.put(deploy, :front_end, fun))
    on_exit(fn -> Application.put_env(:elia, Elia.Deploy, deploy) end)
  end

  # A front-end step that rebuilt, saying so the way the real one does, and
  # telling the test it ran.
  defp rebuilt_front_end(test_pid) do
    stub_front_end(fn root ->
      send(test_pid, {:front_end, root})
      {:ok, " The live tree's front end was rebuilt."}
    end)
  end

  # What the deploy's own steps said, in the order they ran: the front-end step
  # (DEPLOY-19) and the load are stubs in these tests and send to the test
  # process, so the mailbox is that order.
  defp deploy_steps do
    {:messages, messages} = Process.info(self(), :messages)

    Enum.filter(messages, fn
      {:front_end, _root} -> true
      :loaded -> true
      _other -> false
    end)
  end
end
