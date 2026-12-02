defmodule Elia.DeploymentRollbackTest do
  use Elia.DeployCase

  alias Elia.{Deploy, LiveTree, Workspace}
  alias Elia.Deploy.Runner

  # DEPLOY-25: a tree deployed before the record existed has the loaded revision
  # and nothing else, and that revision is still a rollback target.
  test "a tree with only the loaded-revision file still reports a revision to go back to (DEPLOY-25)",
       %{tree: tree} do
    running_server()
    {_id, path} = new_worktree()

    old = head(tree)
    assert :ok = Deploy.record_loaded()

    # The record is gone, the way a tree deployed by an older Elia has none.
    File.rm!(Deploy.record_path())
    assert Deploy.loaded_revision() == old
    assert [%{sha: ^old}] = Deploy.loaded_revisions()

    # A deploy loads a new revision, and the one before it is still a target.
    work_on_trunk(path)
    assert {:ok, _message} = hot_reload_untested()
    assert_receive :loaded
    live = head(tree)

    assert [%{sha: ^live}, %{sha: ^old}] = Deploy.loaded_revisions()

    assert {:ok, message} = Deploy.rollback(old, :reload)
    assert message =~ "Rolled live back"
    assert head(tree) == old
  end

  ## The bundle a deploy loads (DEPLOY-24, DEPLOY-31, DEPLOY-32)

  # DEPLOY-24, DEPLOY-31: a build that exits 0 having staged nothing is a failed
  # deploy, not a running app with no hook: `live` is rolled back, nothing is
  # loaded, and the error names the file the browser would have loaded.
  test "a bundle the build did not stage fails the deploy (DEPLOY-24, DEPLOY-31)" do
    running_server()
    tree = front_end_tree()

    # A misconfigured `esbuild`, or one that wrote somewhere else entirely: the
    # build is happy and there is nothing to promote (DEPLOY-32).
    stub_step(:packages, fn _root -> {:ok, ""} end)
    stub_step(:assets, fn _root -> {:ok, ""} end)

    {_id, path} = new_worktree()
    file = work_on_trunk(path)
    live = head(tree)
    before = File.read!(served(tree, "js/app.js"))

    assert {:error, message} = hot_reload_untested()
    assert message =~ "Could not build the live tree's front end (DEPLOY-19)"
    assert message =~ "priv/static/assets/js/app.js"
    assert message =~ "DEPLOY-24"

    # DEPLOY-32: nothing was promoted, so the bytes a browser fetches are the
    # ones it had, and the attempt left nothing staged behind.
    assert File.read!(served(tree, "js/app.js")) == before
    refute File.exists?(staged(tree, "js/app.js"))

    # Nothing is deployed, and the live tree is the one it was (DEPLOY-5).
    assert head(tree) == live
    assert branch(tree) == "live"
    refute File.exists?(Path.join(tree, file))
    refute_received :loaded
  end

  # DEPLOY-24, DEPLOY-31: a bundle that is there but empty is no bundle either.
  test "an empty bundle fails the deploy (DEPLOY-24, DEPLOY-31)" do
    running_server()
    tree = front_end_tree()

    stub_step(:packages, fn _root -> {:ok, ""} end)

    # The script is staged and the stylesheet is not: the build is happy and what
    # it staged is not a bundle.
    stub_step(:assets, fn root -> staged_build(root, "// built\n", "") end)

    {_id, path} = new_worktree()
    work_on_trunk(path)
    live = head(tree)
    before = File.read!(served(tree, "css/app.css"))

    assert {:error, message} = hot_reload_untested()
    assert message =~ "priv/static/assets/css/app.css"
    assert head(tree) == live
    # DEPLOY-32: and the stylesheet a browser fetches is the one it had.
    assert File.read!(served(tree, "css/app.css")) == before
    refute_received :loaded
  end

  # DEPLOY-31, DEPLOY-32: what the build stages is what the endpoint serves, and
  # only once the bundle check has passed — so a promotion over the two files a
  # browser fetches is the deploy's last write to the tree.
  test "the bundle the build staged is the bundle the deploy promotes (DEPLOY-31, DEPLOY-32)" do
    running_server()
    tree = front_end_tree()
    before = File.read!(served(tree, "js/app.js"))

    stub_step(:packages, fn _root -> {:ok, ""} end)

    stub_step(:assets, fn root ->
      # Something a build of *this* revision would write, and not what the tree
      # already has.
      staged_build(root, "// a new bundle\n", "body { color: red }\n")
    end)

    {_id, path} = new_worktree()
    work_on_trunk(path)

    assert {:ok, message} = hot_reload_untested()
    assert message =~ "front end was rebuilt"
    assert_receive :loaded

    assert File.read!(served(tree, "js/app.js")) == "// a new bundle\n"
    assert File.read!(served(tree, "css/app.css")) == "body { color: red }\n"
    refute before == File.read!(served(tree, "js/app.js"))

    # DEPLOY-32: the staged copy is not left behind for the next deploy, and a
    # promoted bundle is still nothing for git to see (DEPLOY-31) — the tree is
    # one a deploy can be run in again.
    refute File.exists?(Path.join(tree, "priv/static/assets/.staging"))
    assert Deploy.deployable(tree) == :ok
  end

  ## Going back (DEPLOY-26)

  # DEPLOY-26: going back is a load, not a merge — `live` moves back with a
  # `git reset --hard`, that revision's front end is made current, and it is
  # loaded and recorded.
  test "a rollback moves live back, rebuilds the front end and loads it (DEPLOY-26)" do
    running_server()
    tree = front_end_tree()
    build_front_end_with(self())
    {_id, path} = new_worktree()

    first = head(tree)
    work_on_trunk(path)
    assert {:ok, _message} = hot_reload_untested()
    assert_receive :loaded
    second = head(tree)

    work_on_trunk(path)
    assert {:ok, _message} = hot_reload_untested()
    assert_receive :loaded
    third = head(tree)

    assert {:ok, message} = Deploy.rollback(second, :reload)
    assert message =~ "Rolled live back to #{String.slice(second, 0, 7)}"
    assert message =~ "front end was rebuilt"
    assert_receive :loaded

    assert head(tree) == second
    assert branch(tree) == "live"
    # The tree is behind the trunk again, so the section offers a deploy
    # (CONF-19).
    assert {:ok, %{pending: 1}} = Deploy.status()

    # DEPLOY-17, DEPLOY-25: what a rollback loaded is recorded as loaded by a
    # rollback.
    assert Deploy.loaded_revision() == second

    assert [%{sha: ^second, by: :rollback, mode: :reload}, %{sha: ^third} | _rest] =
             Deploy.loaded_revisions()

    refute first == second
  end

  # DEPLOY-15, DEPLOY-16, DEPLOY-21, DEPLOY-22: a rollback runs in the runner as
  # an operation of its own — one at a time, reporting its steps the way a
  # deploy does.
  test "the runner runs a rollback as an operation of its own (DEPLOY-26)" do
    running_server()
    tree = front_end_tree()
    test_pid = self()

    # The install waits for the test, so it can look at the operation mid-flight.
    stub_step(:packages, fn _root ->
      send(test_pid, {:packages, self()})

      receive do
        :continue -> {:ok, ""}
      after
        30_000 -> {:ok, ""}
      end
    end)

    stub_step(:assets, &staged_build/1)

    {_id, path} = new_worktree()
    Runner.subscribe()

    work_on_trunk(path)
    assert :ok = reload_now()
    first = head(tree)

    work_on_trunk(path)
    assert :ok = reload_now()
    second = head(tree)

    # What the test has settled is done with, so what it looks at next is the
    # rollback's own steps.
    flush_messages()

    assert :ok = Runner.rollback(first, :reload)
    assert_receive {:deploy_started, %{mode: :reload}}, 5_000
    assert_receive {:packages, operation}, 120_000

    # DEPLOY-16: a rollback is an operation, and only one runs at a time.
    assert Runner.rollback(first, :reload) == {:error, :busy}
    assert Runner.start(:reload) == {:error, :busy}

    # DEPLOY-22: the runner says which operation it is, and where it is.
    assert %{
             running: %{
               kind: :rollback,
               mode: :reload,
               sha: ^first,
               step: :packages,
               steps: [%{step: :reset, status: :ok}]
             }
           } = Runner.state()

    send(operation, :continue)
    assert {:ok, message} = await_deploy()
    assert message =~ "Rolled live back"
    assert head(tree) == first
    assert second != first

    assert deploy_progress() == [
             {:reset, :started},
             {:reset, :finished},
             {:packages, :started},
             {:packages, :finished},
             {:assets, :started},
             {:assets, :finished},
             {:load, :started},
             {:load, :finished}
           ]

    # DEPLOY-23: the record says it was a rollback, and where it went.
    assert %{kind: :rollback, mode: :reload, sha: ^first, result: {:ok, _}, finished: %DateTime{}} =
             Deploy.last_deploy()

    assert [%{sha: ^first, by: :rollback} | _rest] = Deploy.loaded_revisions()
  end

  # DEPLOY-25, DEPLOY-26: a rollback is refused, changing nothing, for a
  # revision the app has not run and for the one it is running now.
  test "a rollback refuses a revision the app has not run, or is running now (DEPLOY-26)",
       %{tree: tree} do
    running_server()
    {_id, path} = new_worktree()

    work_on_trunk(path)
    assert {:ok, _message} = hot_reload_untested()
    assert_receive :loaded
    running = head(tree)

    # A commit that exists but was never loaded.
    work_on_trunk(path)
    never_loaded = trunk(tree)
    live = head(tree)

    assert {:error, message} = Deploy.rollback(never_loaded, :reload)
    assert message =~ "has not run"
    assert head(tree) == live
    refute_received :loaded

    # The revision it is running now: there is nothing to go back to.
    assert {:error, message} = Deploy.rollback(running, :reload)
    assert message =~ "nothing to go back to"
    assert head(tree) == live
  end

  # DEPLOY-26, DEPLOY-37: a rollback is the way out of a broken deploy, so a
  # live tree with uncommitted changes puts them aside and goes on rather than
  # refusing to reset.
  test "a rollback puts uncommitted changes aside and goes on (DEPLOY-37)", %{tree: tree} do
    running_server()
    {_id, path} = new_worktree()

    work_on_trunk(path)
    assert {:ok, _message} = hot_reload_untested()
    assert_receive :loaded
    first = head(tree)

    work_on_trunk(path)
    assert {:ok, _message} = hot_reload_untested()
    assert_receive :loaded

    File.write!(Path.join(tree, "lib/hand_edited.ex"), "defmodule HandEdited do\nend\n")

    assert {:ok, message} = Deploy.rollback(first, :reload)
    assert message =~ "put aside in the stash"
    assert head(tree) == first
    refute File.exists?(Path.join(tree, "lib/hand_edited.ex"))
    assert_receive :loaded
    assert LiveTree.git!(tree, ["stash", "list"]) =~ "elia deploy"
  end

  # DEPLOY-14, DEPLOY-26: a tree that isn't set up for deployment is refused
  # before anything runs.
  test "a rollback refuses a live tree that isn't set up for deployment (DEPLOY-26)" do
    plain = Path.join(System.tmp_dir!(), "elia-plain-#{System.unique_integer([:positive])}")
    File.mkdir_p!(plain)
    on_exit(fn -> File.rm_rf!(plain) end)
    Application.put_env(:elia, :runtime_root, plain)

    assert {:error, message} = Deploy.rollback(String.duplicate("a", 40), :reload)
    assert message =~ "not on the branch live"
    assert File.ls!(plain) == []
  end

  # DEPLOY-24, DEPLOY-26: a rollback that fails once `live` has moved puts it
  # back where it was and loads nothing, so the tree it leaves is the one the
  # app is running.
  test "a rollback whose front end fails puts live back and loads nothing (DEPLOY-26)" do
    running_server()
    tree = front_end_tree()
    test_pid = self()

    # The build asks the test whether it should work, so the rollback's own
    # build can fail where the deploys' did not.
    stub_step(:packages, fn _root -> {:ok, ""} end)

    stub_step(:assets, fn root ->
      send(test_pid, {:assets, self()})

      receive do
        :ok -> staged_build(root)
        :fail -> {:error, "mix assets.build exited with 1"}
      after
        30_000 -> {:error, "the test did not answer"}
      end
    end)

    {_id, path} = new_worktree()

    Runner.subscribe()

    work_on_trunk(path)
    assert :ok = Runner.start(:reload, skip_tests: true)
    assert_receive {:assets, deploy}, 120_000
    send(deploy, :ok)
    assert {:ok, _message} = await_deploy()
    assert_receive :loaded
    first = head(tree)

    work_on_trunk(path)
    assert :ok = Runner.start(:reload, skip_tests: true)
    assert_receive {:assets, deploy}, 120_000
    send(deploy, :ok)
    assert {:ok, _message} = await_deploy()
    assert_receive :loaded
    second = head(tree)

    assert :ok = Runner.rollback(first, :reload)
    assert_receive {:assets, rollback}, 120_000
    send(rollback, :fail)

    assert {:error, message} = await_deploy()
    assert message =~ "Could not build the live tree's front end (DEPLOY-19)"
    assert message =~ "mix assets.build exited with 1"

    # `live` is back where it was, and nothing was loaded.
    assert head(tree) == second
    assert branch(tree) == "live"
    refute_received :loaded
    assert Deploy.loaded_revision() == second

    assert %{kind: :rollback, sha: ^first, result: {:error, _}, steps: steps} =
             Deploy.last_deploy()

    assert Enum.map(steps, & &1.step) == [:reset, :packages, :assets]
    assert [%{status: :ok}, %{status: :ok}, %{status: {:failed, _}}] = steps
  end

  # DEPLOY-23, DEPLOY-25: a restart deploy records the revision the server comes
  # back on, and how it loaded it, before the server stops (DEPLOY-17).
  test "a restart deploy records what it did before the server stops (DEPLOY-23)",
       %{tree: tree} do
    running_server()
    stop_server_with(self())
    # DEPLOY-33, RESTART-12: a restart is only offered where something outside
    # the VM would bring the server back.
    supervised()
    {_id, path} = new_worktree()
    work_on_trunk(path)

    Runner.subscribe()
    assert :ok = Runner.start(:restart, skip_tests: true)
    assert {:ok, message} = await_deploy()
    assert message =~ "Restarting the server"
    assert_receive {:stop, status}
    assert status != 0

    live = head(tree)

    assert %{kind: :deploy, mode: :restart, sha: ^live, step: nil, steps: steps} =
             Deploy.last_deploy()

    assert List.last(steps).step == :restart
    assert [%{sha: ^live, by: :deploy, mode: :restart} | _rest] = Deploy.loaded_revisions()
  end

  # DEPLOY-33: a server nothing would bring back is not restarted — the operation
  # refuses before it deploys, rather than stopping the server for good.
  test "a server nothing would bring back is not restarted (DEPLOY-33)", %{tree: tree} do
    running_server()
    stop_server_with(self())
    {_id, path} = new_worktree()
    work_on_trunk(path)
    live = head(tree)

    assert {:error, reason} = Deploy.restart()
    assert reason =~ "Restarting is only available when the server runs"
    assert reason =~ "bin/serve"

    # Nothing was deployed and nothing was stopped: `live` is where it was, and
    # the running app never heard about it.
    assert head(tree) == live
    refute_received {:stop, _status}
    refute_received :loaded
  end

  ## What the last deploy brought (DEPLOY-27)

  # DEPLOY-27, DASH-14: what the revision the app runs has that the one it ran
  # before it does not — the changes the dashboard's "What's new" card lists.
  test "changes/1 reports what the last deploy brought (DEPLOY-27)", %{tree: tree} do
    # The app starts on what the tree has checked out (DEPLOY-17), so there is
    # nothing to compare it with yet.
    running = head(tree)
    assert :ok = Deploy.record_loaded()
    assert {:ok, %{commits: [], at: %DateTime{}, before: nil}} = Deploy.changes()

    # A deploy: the trunk moves, then the deploy fast-forwards `live` onto it and
    # loads it (DEPLOY-5, DEPLOY-13).
    LiveTree.git!(tree, ["checkout", "master"])
    first = trunk_commit(tree, "feat: the first change")
    second = trunk_commit(tree, "fix: the second change")
    LiveTree.git!(tree, ["checkout", "live"])
    assert {_, 0} = git(tree, ["merge", "--ff-only", "master"])
    assert :ok = Deploy.record_loaded()

    assert {:ok, %{commits: commits, at: %DateTime{}, before: before}} = Deploy.changes()

    # Newest first, each with its sha, the abbreviated one a page shows, and the
    # commit's subject — and the revision the app was already on is not one of
    # the changes the deploy brought.
    assert before == String.slice(running, 0, 7)

    assert Enum.map(commits, & &1.sha) == [second, first]
    assert Enum.map(commits, & &1.short) == [slice(second), slice(first)]
    assert Enum.map(commits, & &1.subject) == ["fix: the second change", "feat: the first change"]
    refute Enum.any?(commits, &(&1.sha == running))
  end

  # DEPLOY-27: a merge is not a change of its own, so what a deploy brought is
  # the commits it really made, not the merges that carried them.
  test "changes/1 leaves merge commits out (DEPLOY-27)", %{tree: tree} do
    assert :ok = Deploy.record_loaded()

    LiveTree.git!(tree, ["checkout", "master"])
    trunk_commit(tree, "feat: the trunk's own change")
    LiveTree.git!(tree, ["checkout", "-b", "side"])
    trunk_commit(tree, "fix: a change on a side branch")
    LiveTree.git!(tree, ["checkout", "master"])
    LiveTree.git!(tree, ["merge", "--no-ff", "side", "-m", "merge: the side branch"])
    LiveTree.git!(tree, ["checkout", "live"])
    assert {_, 0} = git(tree, ["merge", "--ff-only", "master"])
    assert :ok = Deploy.record_loaded()

    assert {:ok, %{commits: commits}} = Deploy.changes()

    subjects = Enum.map(commits, & &1.subject)
    assert "feat: the trunk's own change" in subjects
    assert "fix: a change on a side branch" in subjects
    refute "merge: the side branch" in subjects
  end

  # DEPLOY-27: a range git cannot read is an error the page renders, not a crash
  # behind it.
  test "changes/1 reports a range it cannot read (DEPLOY-27)", %{tree: tree} do
    # A record naming a revision the tree does not have, the way a tree moved
    # underneath the record would leave one.
    assert :ok =
             Deploy.write_record(tree, %{
               running: nil,
               last: nil,
               loaded: [
                 %{
                   sha: String.duplicate("0", 40),
                   at: DateTime.utc_now(),
                   by: :deploy,
                   mode: :reload
                 },
                 %{sha: head(tree), at: DateTime.utc_now(), by: :deploy, mode: :reload}
               ]
             })

    assert {:error, reason} = Deploy.changes()
    assert reason =~ "0000000"
  end

  ## Pushing a project's trunk to a remote (DEPLOY-41 to DEPLOY-44)

  # DEPLOY-41, DEPLOY-43, DEPLOY-44: `master` goes to the remote it names with
  # one `git push <remote> master`, the folder's own `<remote>/master` ref
  # follows it, and nothing of a deploy happens: no step, no record entry, no
  # load, no rollback. The branch checked out is nothing to it: what is sent is
  # the trunk (PROJ-56).
  test "push/2 sends the trunk to the remote it names", %{tree: tree} do
    remote = remote(tree)

    # DEPLOY-44: the folder's own remotes, as git lists them.
    assert {:ok, ["origin"]} = Deploy.remotes(tree)

    # PROJ-56: the tree works on `live` and its trunk has a change that branch
    # does not, so a push that sent the branch checked out would send another
    # commit than the one asserted below.
    {_, 0} = git(tree, ["checkout", "master"])
    trunk_commit(tree, "feat: a change only the trunk has")
    {_, 0} = git(tree, ["checkout", "live"])
    assert branch(tree) == "live"
    assert LiveTree.sha(tree, "master") != LiveTree.sha(tree, "live")

    # DEPLOY-43: nothing has been pushed to it from this folder, so it has no
    # `origin/master` of its own — and what a push would send is the trunk.
    assert {:ok, %{pending: nil}} = Deploy.pending(tree, "origin")

    assert {:ok, message} = Deploy.push(tree, "origin")
    assert message =~ "Pushed master to origin"
    assert message =~ "master -> master"
    assert LiveTree.sha(remote, "master") == LiveTree.sha(tree, "master")

    # DEPLOY-43: the ref the folder holds has caught up with the remote.
    assert {:ok, %{pending: 0}} = Deploy.pending(tree, "origin")

    # DEPLOY-41: a push is no deploy — git says it had nothing to send, and the
    # runner took no step and the record nothing (DEPLOY-21, DEPLOY-23).
    assert {:ok, message} = Deploy.push(tree, "origin")
    assert message =~ "nothing to push"
    assert Runner.running() == nil
    assert Runner.last() == nil
    assert Deploy.read_record(tree) == %{running: nil, last: nil, loaded: []}
  end

  # DEPLOY-44: a folder with several remotes has every one of them, and each is
  # pushed to by name — one says nothing about another (PROJ-56).
  test "remotes/1 names every remote a folder has (DEPLOY-44)", %{tree: tree} do
    backup = remote(tree, "backup")
    origin = remote(tree, "origin")

    assert {:ok, ["backup", "origin"]} = Deploy.remotes(tree)

    assert {:ok, _message} = Deploy.push(tree, "backup")
    assert LiveTree.sha(backup, "master") == LiveTree.sha(tree, "master")
    assert {:ok, %{pending: 0}} = Deploy.pending(tree, "backup")
    # DEPLOY-43: the other remote has nothing yet.
    assert {:ok, %{pending: nil}} = Deploy.pending(tree, "origin")

    assert {:ok, _message} = Deploy.push(tree, "origin")
    assert LiveTree.sha(origin, "master") == LiveTree.sha(tree, "master")
  end

  # DEPLOY-44: a folder with no remotes has an empty list rather than an error,
  # and one that is no git repository at all has git's own reason — which a
  # folder that is gone answers the same way (PROJ-27, PROJ-57).
  test "a folder that is no git repository has no remotes (DEPLOY-44)" do
    plain = Path.join(System.tmp_dir!(), "elia-plain-#{System.unique_integer([:positive])}")
    File.mkdir_p!(plain)
    on_exit(fn -> File.rm_rf!(plain) end)

    assert {:error, reason} = Deploy.remotes(plain)
    assert is_binary(reason) and reason != ""

    gone = Path.join(plain, "gone")
    assert {:error, _reason} = Deploy.remotes(gone)
  end

  # DEPLOY-43: a folder whose trunk a remote does not have at all — nothing has
  # ever been pushed to it — says so rather than counting commits.
  test "pending/2 counts what a remote is missing (DEPLOY-43)", %{tree: tree} do
    remote(tree)
    {_, 0} = git(tree, ["checkout", "master"])

    assert {:ok, %{pending: nil}} = Deploy.pending(tree, "origin")

    assert {:ok, _message} = Deploy.push(tree, "origin")
    trunk_commit(tree, "feat: one more change")
    assert {:ok, %{pending: 1}} = Deploy.pending(tree, "origin")
  end

  # DEPLOY-41, DEPLOY-43: a remote the folder does not have is nothing to push
  # to and says so, rather than failing obscurely.
  test "a folder with no such remote is reported as such (DEPLOY-41)" do
    assert {:error, reason} = Deploy.pending(Workspace.runtime_root(), "origin")
    assert reason =~ "no origin remote"

    assert {:error, message} = Deploy.push(Workspace.runtime_root(), "origin")
    assert message =~ "Could not push master to origin"
  end

  # DEPLOY-41: a push the remote refuses — there, because it has commits the
  # trunk does not — comes back as the page's own message rather than as a
  # crash: what the project's next control to it reports (PROJ-58).
  test "a refused push is reported (DEPLOY-41)", %{tree: tree} do
    remote(tree)
    {_, 0} = git(tree, ["checkout", "master"])
    trunk_commit(tree, "feat: the trunk's change")
    assert {:ok, _message} = Deploy.push(tree, "origin")

    # The trunk is moved back behind what the remote now has: the push a remote
    # refuses, because it would drop commits.
    LiveTree.git!(tree, ["reset", "--hard", "HEAD~1"])

    assert {:error, reason} = Deploy.push(tree, "origin")
    assert reason =~ "Could not push master to origin"
    assert reason =~ "rejected"
  end

  # DEPLOY-42, ISOL-5: the push is the one thing Elia runs outside the jail,
  # because what it needs — a credential store, an SSH key, `~/.gitconfig` — is
  # outside it on purpose. The remote is outside the folder the jail holds, so a
  # jailed `git push` could not reach it (ISOL-13): this passes only because the
  # push leaves the jail.
  @tag skip:
         if(Elia.Shell.available?(),
           do: false,
           else: "bubblewrap is not available (ISOL-12)"
         )
  test "the push runs outside the jail (DEPLOY-42)", %{tree: tree} do
    # The suite runs commands unjailed (config/test.exs, ISOL-24); a jailed call
    # is the exception, turned on for the calls that ask for it.
    previous = Application.get_env(:elia, Elia.Shell)
    Application.put_env(:elia, Elia.Shell, Keyword.put(previous, :jail, true))
    on_exit(fn -> Application.put_env(:elia, Elia.Shell, previous) end)

    remote = remote(tree)
    trunk_commit(tree, "feat: a change to send")

    assert Elia.Shell.jailed?()
    assert {:ok, message} = Deploy.push(tree, "origin")
    assert message =~ "Pushed master to origin"
    assert LiveTree.sha(remote, "master") == LiveTree.sha(tree, "master")
  end

  ## Helpers

  # A commit on the trunk with a subject of its own, so what a deploy brought
  # can be asserted on by name (DEPLOY-27).
  defp trunk_commit(tree, subject) do
    name = "trunk_#{System.unique_integer([:positive])}"
    File.write!(Path.join(tree, "lib/#{name}.ex"), "defmodule #{Macro.camelize(name)} do\nend\n")
    commit(tree, subject)
  end

  # DEPLOY-24, DEPLOY-31, DEPLOY-32: the bundle where the two of them live — the
  # two entry points the endpoint serves, and the staging directory a build
  # writes before the promotion moves them.
  defp served(root, file), do: Path.join([root, "priv/static/assets", file])

  # DEPLOY-40: the suite is left out here — this test is about the rollback —
  # so the two deploys it makes pay for no `mix test` in their tree.
  # A deploy run in the runner, waited out, for a test that only needs the
  # revision it loaded and not the steps of the deploy itself.
  defp reload_now do
    assert :ok = Runner.start(:reload, skip_tests: true)
    assert_receive {:packages, operation}, 120_000
    send(operation, :continue)
    assert {:ok, _message} = await_deploy()
    assert_receive :loaded
    :ok
  end

  # Forgets the messages a test is done with, so what it looks at next is only
  # what happened after.
  defp flush_messages do
    receive do
      _message -> flush_messages()
    after
      0 -> :ok
    end
  end

  # A bare repository outside the tree, the way a remote is: what a jail does
  # not hold (ISOL-13), and what the push still has to reach (DEPLOY-42). A
  # project's folder may have more than one, so the test names it (DEPLOY-44).
  defp remote(tree, name \\ "origin") do
    path = Path.join(System.tmp_dir!(), "elia-#{name}-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(path) end)
    LiveTree.origin(tree, path, name)
  end

  defp slice(sha), do: String.slice(sha, 0, 7)
end
