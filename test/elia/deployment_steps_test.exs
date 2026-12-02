defmodule Elia.DeploymentStepsTest do
  use Elia.DeployCase

  alias Elia.{Agent, Deploy, Explorer, FakeLLM, LiveTree, Projects, Store, Workspace}
  alias Elia.Deploy.Runner
  alias Elia.LLM.Message

  # A test that needs the jail's effect skips where bubblewrap is missing
  # (ISOL-12); the ones that only build the argv don't.
  @jail_skip if(Elia.Shell.available?(),
               do: false,
               else: "bubblewrap is not available (ISOL-12)"
             )

  # DEPLOY-6, HOT-5
  test "hot reload deploys, then reloads the running app", %{tree: tree} do
    running_server()
    {_id, path} = new_worktree()
    file = work_on_trunk(path)

    before = head(tree)
    assert {:ok, message} = hot_reload_untested()

    assert_received :loaded
    assert message =~ "merged into live"
    assert message =~ "Recompiled and reloaded"
    assert head(tree) != before
    assert File.exists?(Path.join(tree, file))
    # HOT-10: this reload changed no supervised process, so it says nothing
    # about a restart.
    assert message =~ "Recompiled and reloaded"
    refute message =~ "restart"
  end

  # HOT-11: a reload loads what the tree's own compile changed, even though that
  # compile happened in a command of its own — the deploy's front-end step,
  # jailed (ISOL-13) — whose `{:modules_compiled, …}` this server's Mix listener
  # never hears. So the modules whose compiled files are newer than this
  # server's start are purged, and the reload's own compile then loads them. A
  # test run compiles nothing while it runs, so the purge is pointed at a
  # scratch ebin rather than the app's own.
  test "a reload purges the modules the tree compiled since the server started (HOT-11)" do
    ebin = Path.join(Elia.TestRun.tmp_dir(), "purge-ebin")
    File.mkdir_p!(ebin)

    # Two modules loaded in this VM, each with the beam the tree would have
    # written for it: one the tree compiled before this server started, one it
    # compiled after.
    {before, before_beam} = scratch_module(ebin, "CompiledBefore")
    {since, _since_beam} = scratch_module(ebin, "CompiledSince")
    # A time well before this server started.
    File.touch!(before_beam, System.os_time(:second) - 86_400)

    assert :code.is_loaded(before)
    assert :code.is_loaded(since)

    assert Deploy.purge_recompiled(ebin) == [since]

    refute :code.is_loaded(since)
    assert :code.is_loaded(before)
  end

  # HOT-10
  test "a reload names the supervised processes only a restart starts or stops" do
    running_server()

    # What the server is running is what the loaded code asks for, so a reload
    # has nothing to warn about — and this is also what holds the one child list
    # (`Elia.Application.children/0`) to the tree that was started.
    assert Deploy.changed_children() == %{missing: [], extra: []}
    assert Deploy.restart_notice() == ""

    # A process a deploy adds is not running: a reload cannot start it, so it is
    # named (DEPLOY-6, DEPLOY-7).
    added = {Registry, keys: :unique, name: Elia.Test.Registry.Never}
    changes = Deploy.changed_children([added | Elia.Application.children()])
    assert changes == %{missing: [Elia.Test.Registry.Never], extra: []}
    assert Deploy.restart_notice(changes) =~ "Not running: Elia.Test.Registry.Never"

    # And one the code no longer asks for keeps running until a restart stops it.
    removed = List.delete(Elia.Application.children(), Elia.Push.Viewers)
    changes = Deploy.changed_children(removed)
    assert changes == %{missing: [], extra: [Elia.Push.Viewers]}
    assert Deploy.restart_notice(changes) =~ "Still running"
    assert Deploy.restart_notice(changes) =~ "Elia.Push.Viewers"
  end

  # DEPLOY-6, HOT-6
  test "a compile error is reported, truncated" do
    running_server()
    output = String.duplicate("x", 30_000)

    Application.put_env(
      :elia,
      Elia.Deploy,
      Keyword.put(Application.get_env(:elia, Elia.Deploy, []), :load, fn _endpoint ->
        {:error, output}
      end)
    )

    {_id, path} = new_worktree()
    work_on_trunk(path)

    assert {:error, message} = hot_reload_untested()
    assert message =~ "Compilation failed:"
    assert String.length(message) < 21_000
  end

  # DEPLOY-6, HOT-2, HOT-7
  test "hot reload is only available with the endpoint's code reloader on", %{tree: tree} do
    # The suite runs with the code reloader off (config/test.exs, HOT-7); the
    # value is read at runtime, so a test can turn it off as well (HOT-2).
    endpoint = Application.get_env(:elia, EliaWeb.Endpoint)
    Application.put_env(:elia, EliaWeb.Endpoint, Keyword.put(endpoint, :code_reloader, false))
    on_exit(fn -> Application.put_env(:elia, EliaWeb.Endpoint, endpoint) end)

    {_id, path} = new_worktree()
    work_on_trunk(path)

    before = head(tree)
    refute Deploy.hot_reload_available?()
    assert {:error, message} = Deploy.hot_reload()
    assert message =~ "code_reloader"
    assert head(tree) == before
  end

  # DEPLOY-7, DEPLOY-33, RESTART-11, RESTART-1, RESTART-2
  test "restart deploys and restarts the server on a non-zero status", %{tree: tree} do
    running_server()
    stop_server_with(self())
    # DEPLOY-33, RESTART-12: the marker `bin/serve` exports is what makes a
    # restart possible at all.
    supervised()

    {_id, path} = new_worktree()
    work_on_trunk(path)

    before = head(tree)
    assert {:ok, message} = restart_untested()

    # A non-zero status is what makes `bin/serve` start the server again.
    assert_receive {:stop, status}
    assert status != 0
    assert message =~ "merged into live"
    assert message =~ "Restarting the server"
    assert head(tree) != before
  end

  # DEPLOY-7, DEPLOY-33, RESTART-2, RESTART-12: whether a restart is possible is
  # one check on the marker `bin/serve` exports, not a second copy of whether the
  # code reloader is on (DEPLOY-6, HOT-2) — so a server started by hand in a
  # shell, which has the reloader but nothing to bring it back, is refused.
  test "restart refuses when nothing would bring the server back", %{tree: tree} do
    {_id, path} = new_worktree()
    work_on_trunk(path)

    before = head(tree)

    # The suite runs the reloader off (config/test.exs, HOT-7), so this test says
    # what it is: the marker is the whole question.
    assert {:error, message} = Deploy.restartable?()
    assert message =~ "bin/serve"
    assert {:error, ^message} = Deploy.restart()
    refute_received {:stop, _}
    assert head(tree) == before

    # With the marker, the same tree, and nothing else changed, is restartable.
    supervised()
    assert Deploy.restartable?() == :ok
  end

  # DEPLOY-10 (retired), STORE-23: deleting a chat removes its saved file and
  # nothing else. The harness removes no worktree and no branch for a chat any
  # more, so the one a chat made for itself (DEPLOY-28) stays where it is.
  test "deleting a chat removes its saved file and leaves the tree alone", %{tree: tree} do
    id = Agent.new_id()
    path = LiveTree.worktree(tree, id)
    on_exit(fn -> File.rm_rf!(path) end)

    # A saved chat, so deleting it has something to delete.
    File.mkdir_p!(Store.dir())

    File.write!(
      Path.join(Store.dir(), id <> ".term"),
      :erlang.term_to_binary(%{messages: []})
    )

    assert :ok = Store.delete(id)

    refute Store.exists?(id)
    assert File.dir?(path)
    assert File.exists?(Path.join(path, "mix.exs"))
    assert branch(path) == "chat/#{id}"
    assert {_, 0} = git(tree, ["rev-parse", "--verify", "--quiet", "refs/heads/chat/#{id}"])
  end

  # SUBTASK-23, SUBTASK-25, SUBTASK-30
  test "a sub-task works in its parent's folder, and the parent merges its work", %{
    tree: tree
  } do
    parent = chat()
    # DEPLOY-28: the parent makes itself a worktree before it changes code — its
    # own step, not the harness's — and the child's is forked from its branch.
    path = LiveTree.worktree(tree, parent)
    on_exit(fn -> File.rm_rf!(path) end)
    test_pid = self()

    parent_turn = fn request ->
      cond do
        counts(request, "spawn_task") == 0 ->
          reply([
            FakeLLM.tool_call("s1", "spawn_task", %{"title" => "T", "brief" => "Write a note."})
          ])

        counts(request, "await_task") == 0 ->
          reply([FakeLLM.tool_call("a1", "await_task", %{"task_id" => spawned(request)})])

        true ->
          reply([Message.text("Done.")])
      end
    end

    # The child, in the worktree it made for itself, writes its note and commits
    # it, then marks its chat done, which is what ends its task (SUBTASK-33).
    child_turn = fn request ->
      if counts(request, "mark_done") > 0 do
        reply([Message.text("Done.")])
      else
        # STORE-18: a running child is read from the saved chats — its chat is
        # saved before its session starts (SUBTASK-5), so it is here.
        [%{id: child}] = Elia.Store.children(parent)
        child_path = LiveTree.worktree(tree, child, "chat/#{parent}")
        File.write!(Path.join(child_path, "child-note.txt"), "child")
        LiveTree.commit(child_path, "child note")
        send(test_pid, {:child, child})

        reply([
          Message.text("wrote it"),
          FakeLLM.tool_call("d1", "mark_done", %{})
        ])
      end
    end

    queue(router(parent_turn, child_turn))

    before = head(path)
    :ok = Agent.send_message(parent, "go")
    await_status(parent, :awaiting_approval)
    :ok = Agent.approve(parent, "s1")
    await_status(parent, :idle)

    assert_receive {:child, child}

    # SUBTASK-23, SUBTASK-30: the child's workspace is its parent's — the live
    # tree, with nothing forked for it by the harness (DEPLOY-1, DEPLOY-28).
    assert session_workspace(child) == tree
    assert session_workspace(parent) == tree

    # The worktree the child made for itself is its own, on its own branch,
    # forked from its parent's, so its work never touches the tree while it runs.
    child_path = Path.join([tree, "tmp", "worktrees", child])
    on_exit(fn -> File.rm_rf!(child_path) end)
    assert child_path != path
    assert branch(child_path) == "chat/#{child}"
    assert head(child_path) != before
    assert File.read!(Path.join(child_path, "child-note.txt")) == "child"

    # SUBTASK-25: the harness does not merge it. The work stays on the child's
    # branch, and the parent's worktree and the live tree are untouched.
    refute File.exists?(Path.join(path, "child-note.txt"))
    refute File.exists?(Path.join(tree, "child-note.txt"))
    assert head(path) == before

    # The parent brings it in itself, fast-forward, as the instruction says.
    assert {_, 0} = LiveTree.git(path, ["merge", "--ff-only", "chat/#{child}"])
    assert File.read!(Path.join(path, "child-note.txt")) == "child"
    assert branch(path) == "chat/#{parent}"
    assert head(path) == head(child_path)

    # And its result is what it said about itself (SUBTASK-9): the id and the
    # summary, with nothing about its files or its commit — its branch is where
    # that lives.
    result =
      Agent.snapshot(parent).messages
      |> Enum.find_value(fn
        %Message{role: :tool, content: [%{tool_call_id: "a1"} = result]} -> result
        _message -> nil
      end)

    assert %{content: content, is_error: false} = result

    assert %{"summary" => "wrote it", "task_id" => ^child} =
             decoded = Jason.decode!(content)

    assert Map.keys(decoded) |> Enum.sort() == ["summary", "task_id"]
    stop_session(child)
  end

  # SUBTASK-23, SUBTASK-25, SUBTASK-33
  test "a sub-task that ends its turn without marking its chat done keeps its work on its own branch",
       %{tree: tree} do
    parent = chat()
    # DEPLOY-28: the parent makes itself a worktree before it changes code.
    path = LiveTree.worktree(tree, parent)
    on_exit(fn -> File.rm_rf!(path) end)
    test_pid = self()

    parent_turn = fn request ->
      cond do
        counts(request, "spawn_task") == 0 ->
          reply([
            FakeLLM.tool_call("s1", "spawn_task", %{"title" => "T", "brief" => "Write a note."})
          ])

        counts(request, "await_task") == 0 ->
          reply([FakeLLM.tool_call("a1", "await_task", %{"task_id" => spawned(request)})])

        true ->
          reply([Message.text("Checked.")])
      end
    end

    # The child writes its note, commits it, and ends its turn without marking
    # its chat done — so its task is not over (SUBTASK-34) and the parent's wait
    # goes on (SUBTASK-27).
    child_turn = fn request ->
      if after_tools?(request) do
        reply([Message.text("Done.")])
      else
        # STORE-18: a running child is read from the saved chats (SUBTASK-34).
        [%{id: child}] = Elia.Store.children(parent)
        child_path = LiveTree.worktree(tree, child, "chat/#{parent}")
        File.write!(Path.join(child_path, "child-note.txt"), "child")
        File.write!(Path.join(child_path, "wip.txt"), "wip")
        LiveTree.commit(child_path, "child note")
        send(test_pid, {:child, child})

        reply([Message.text("Stuck on the name.")])
      end
    end

    queue(router(parent_turn, child_turn))

    :ok = Agent.send_message(parent, "go")
    await_status(parent, :awaiting_approval)
    :ok = Agent.approve(parent, "s1")

    assert_receive {:child, child}
    child_path = Path.join([tree, "tmp", "worktrees", child])
    on_exit(fn -> File.rm_rf!(child_path) end)

    # SUBTASK-25: nothing is merged — the parent's worktree is untouched and the
    # work stays on the child's branch, which the child made for itself
    # (SUBTASK-23, DEPLOY-28).
    assert File.read!(Path.join(child_path, "child-note.txt")) == "child"
    refute File.exists?(Path.join(path, "child-note.txt"))
    assert head(path) != head(child_path)
    assert branch(child_path) == "chat/#{child}"

    # SUBTASK-34: the child's turn is over and its task is not, so the parent is
    # still waiting for it. STORE-18: that is read from the child's own chat.
    await_idle(child)
    assert [%{id: ^child, done: false}] = Elia.Store.children(parent)
    assert Agent.snapshot(parent).status == :running

    # SUBTASK-33: the user marks the child's chat done, and the task ends with
    # what the child said last — still unmerged.
    assert {:ok, true} = Agent.set_done(child, true)
    await_status(parent, :idle)

    assert %{"summary" => "Stuck on the name.", "task_id" => ^child} =
             session_json(parent, "await_task", 0)

    refute File.exists?(Path.join(path, "child-note.txt"))
    assert head(path) != head(child_path)

    stop_session(child)
  end

  # DEPLOY-4, EXPL-15
  test "the file explorer browses the live tree for Elia's own project", %{tree: tree} do
    assert {:ok, entries} = Explorer.list("", Projects.harness().folder)
    assert Enum.any?(entries, &(&1.name == "mix.exs"))
    assert Explorer.read("mix.exs", Projects.harness().folder) |> elem(0) == :ok
    assert Projects.harness().folder == tree
  end

  # DEPLOY-8, DEPLOY-11
  test "a request never reloads code, and there is no guarded-file list" do
    assert Deploy.reload(EliaWeb.Endpoint, []) == :ok
    assert Deploy.reload(EliaWeb.Endpoint) == :ok
    refute Code.ensure_loaded?(Elia.Guarded)
  end

  # ISOL-1, ISOL-12: on a host where the jail is wanted and bubblewrap is
  # missing, every command says the jail was skipped (ISOL-12) — and the deploy's
  # git calls read git's own output from below that notice, so the live tree
  # isn't mistaken for a dirty one and a deploy still works.
  test "the deploy's git calls go through Elia.Shell, so a missing jail doesn't corrupt them", %{
    tree: tree
  } do
    {_id, path} = new_worktree()
    work_on_trunk(path)

    with_jail([bwrap: "/nonexistent/bwrap"], fn ->
      refute Elia.Shell.available?()

      assert Deploy.deployable() == :ok
      assert {:ok, %{pending: 1}} = Deploy.status()

      before = head(tree)
      assert {:ok, message} = deploy_untested()
      assert message =~ "merged into live"
      assert head(tree) != before
    end)
  end

  # ISOL-14, ISOL-15, DEPLOY-5: the deploy's suite run is jailed, and no chat's
  # setting is involved — a caller with no chat gets the default, which is on.
  # Here the host wants the jail but has no bubblewrap, so the run says it was
  # skipped (ISOL-12): the notice can only come from a run that asked for the
  # jail. A failing suite still aborts the deploy and the user sees its output.
  test "the deploy's suite run is jailed, and a failure still aborts the deploy", %{tree: tree} do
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

    with_jail([bwrap: "/nonexistent/bwrap"], fn ->
      refute Elia.Shell.available?()
      assert {:tests_failed, output} = Deploy.deploy()

      assert output =~ "[jail: skipped, bubblewrap is unavailable]"
      assert output =~ "1 failure"
      assert head(tree) == live
      refute File.exists?(Path.join(tree, "test/broken_test.exs"))
    end)
  end

  # ISOL-14: with the host allowing the jail, the merged trunk's suite really
  # runs in the live tree, jailed — the live tree is writable inside it.
  @tag skip: @jail_skip
  test "the merged trunk's suite runs jailed in the live tree", %{tree: tree} do
    {_id, path} = new_worktree()
    work_on_trunk(path)

    with_jail(fn ->
      assert Elia.Shell.available?()

      assert {:ok, message} = Deploy.deploy()
      assert message =~ "merged into live"
    end)

    assert head(tree) == trunk(tree)
  end

  ## What a deploy is doing (DEPLOY-21 to DEPLOY-23)

  # DEPLOY-21: one place names a step, so the two pages that render them cannot
  # disagree about the wording.
  test "a step has one short label (DEPLOY-21)" do
    assert Deploy.step_label(:tests) == "Running the tests in the live tree"

    for step <- [:merge, :deps, :tests, :packages, :assets, :front_end, :reset, :load, :restart] do
      assert is_binary(Deploy.step_label(step))
      assert String.length(Deploy.step_label(step)) > 5
    end
  end

  # DEPLOY-21, DEPLOY-22: a deploy reports each step as it takes it, in the
  # order the code takes them, and the runner holds them.
  test "a deploy reports its steps in the order it takes them (DEPLOY-21)" do
    running_server()
    front_end_tree()
    build_front_end_with(self())

    {_id, path} = new_worktree()
    work_on_trunk(path)

    Runner.subscribe()
    assert :ok = Runner.start(:reload)
    assert_receive {:deploy_started, %{mode: :reload}}, 5_000
    assert {:ok, message} = await_deploy()
    assert message =~ "front end was rebuilt"

    assert deploy_progress() == [
             {:merge, :started},
             {:merge, :finished},
             {:deps, :started},
             {:deps, :finished},
             {:tests, :started},
             {:tests, :finished},
             {:packages, :started},
             {:packages, :finished},
             {:assets, :started},
             {:assets, :finished},
             {:load, :started},
             {:load, :finished}
           ]

    # Every step it reported has a label a page can render.
    for {step, _phase} <- deploy_progress(), do: assert(Deploy.step_label(step) != "")
  end

  # DEPLOY-21: a step that is never reached is never reported, so what a deploy
  # reports says where it stopped — and each step says how it went.
  test "a deploy that stops at the tests reports no step after them (DEPLOY-21)" do
    running_server()
    tree = front_end_tree()
    build_front_end_with(self())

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

    before = head(tree)
    Runner.subscribe()
    assert :ok = Runner.start(:reload)
    assert {:tests_failed, output} = await_deploy()
    assert output =~ "1 failure"

    assert deploy_progress() == [
             {:merge, :started},
             {:merge, :finished},
             {:deps, :started},
             {:deps, :finished},
             {:tests, :started},
             {:tests, :finished}
           ]

    # DEPLOY-22: the runner keeps the steps that finished, with how long each
    # took and whether it succeeded.
    assert %{running: nil, last: %{steps: steps}} = Runner.state()
    assert Enum.map(steps, & &1.step) == [:merge, :deps, :tests]
    assert [%{status: :ok}, %{status: :ok}, %{status: {:failed, _}}] = steps
    assert Enum.all?(steps, &is_integer(&1.ms))

    # Nothing is deployed (DEPLOY-5).
    assert head(tree) == before
  end

  # DEPLOY-21: with nothing to merge no suite runs, so those steps are not
  # reported either (DEPLOY-5, DEPLOY-20).
  test "a deploy with nothing to merge reports only the steps it takes (DEPLOY-21)" do
    running_server()
    front_end_tree()
    build_front_end_with(self())

    Runner.subscribe()
    assert :ok = Runner.start(:reload)
    assert {:ok, message} = await_deploy()
    assert message =~ "Nothing to deploy"

    assert deploy_progress() == [
             {:packages, :started},
             {:packages, :finished},
             {:assets, :started},
             {:assets, :finished},
             {:load, :started},
             {:load, :finished}
           ]
  end

  # DEPLOY-40: a deploy can be asked to leave the live tree's suite out. It is
  # the same deploy in every other respect — it merges, fetches the trunk's
  # dependencies, makes the front end current and loads — so a merge whose suite
  # fails is kept rather than rolled back, no `:tests` step is reported
  # (DEPLOY-21), and the message says the suite was skipped rather than that it
  # passed.
  test "a deploy asked to leave the suite out keeps an untested merge (DEPLOY-40)" do
    running_server()
    tree = front_end_tree()
    build_front_end_with(self())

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

    Runner.subscribe()
    assert :ok = Runner.start(:reload, skip_tests: true)
    assert {:ok, message} = await_deploy()

    # DEPLOY-40: what it says is that the suite was skipped, so a deploy that
    # left it out is not read as one whose tests passed.
    assert message =~ "merged into live."
    assert message =~ "The test suite was skipped"

    # DEPLOY-40, DEPLOY-21: every step but the suite is taken, and a step the
    # deploy never takes is never reported.
    assert deploy_progress() == [
             {:merge, :started},
             {:merge, :finished},
             {:deps, :started},
             {:deps, :finished},
             {:packages, :started},
             {:packages, :finished},
             {:assets, :started},
             {:assets, :finished},
             {:load, :started},
             {:load, :finished}
           ]

    assert %{running: nil, last: %{steps: steps}} = Runner.state()
    assert Enum.map(steps, & &1.step) == [:merge, :deps, :packages, :assets, :load]

    # The merge is kept, where the suite would have rolled it back (DEPLOY-5).
    assert head(tree) == trunk(tree)
    assert Deploy.loaded_revision() == trunk(tree)
  end

  # DEPLOY-40: running the suite is what a deploy does unless it was asked to
  # leave it out, so the same tree and the same command without the option
  # refuses the merge the suite fails on — and only the option makes the
  # difference.
  test "the same deploy without the option is refused by the suite (DEPLOY-40)" do
    running_server()
    tree = front_end_tree()
    build_front_end_with(self())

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

    before = head(tree)

    Runner.subscribe()
    assert :ok = Runner.start(:reload)
    assert {:tests_failed, output} = await_deploy()
    assert output =~ "1 failure"
    refute output =~ "skipped"

    # Nothing is deployed (DEPLOY-5).
    assert head(tree) == before
  end

  # DEPLOY-22, DEPLOY-23: the runner holds the step in flight, and the record on
  # disk says what the operation is doing while it does it — so an operation the
  # VM dies under leaves a record that has not finished.
  test "the runner holds the step in flight, and the record is written as it goes (DEPLOY-22, DEPLOY-23)" do
    running_server()
    tree = front_end_tree()
    test_pid = self()

    # The install waits here, so the test can look at the operation mid-flight.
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
    work_on_trunk(path)

    Runner.subscribe()
    assert :ok = Runner.start(:reload)
    assert_receive {:packages, operation}, 120_000

    # DEPLOY-22: the runner knows the step it is on and the ones that finished.
    assert %{running: running, last: nil} = Runner.state()
    assert running.kind == :deploy
    assert running.mode == :reload
    assert running.step == :packages
    assert Enum.map(running.steps, & &1.step) == [:merge, :deps, :tests]
    assert Enum.all?(running.steps, &(&1.status == :ok and is_integer(&1.ms)))
    assert %DateTime{} = running.started

    # DEPLOY-23: and so does the record, which outlives this process.
    assert %{
             kind: :deploy,
             mode: :reload,
             sha: nil,
             step: :packages,
             finished: nil,
             result: nil,
             started: %DateTime{},
             steps: steps
           } = Deploy.last_deploy()

    assert Enum.map(steps, & &1.step) == [:merge, :deps, :tests]

    send(operation, :continue)
    assert {:ok, _message} = await_deploy()

    # It finished, so the record says so, and the revision it loaded is the one
    # the app runs now (DEPLOY-17).
    live = head(tree)

    assert %{kind: :deploy, sha: ^live, step: nil, finished: %DateTime{}, result: {:ok, _}} =
             Deploy.last_deploy()

    assert %{running: nil, last: %{steps: steps}} = Runner.state()
    assert Enum.map(steps, & &1.step) == [:merge, :deps, :tests, :packages, :assets, :load]
  end

  # DEPLOY-23, DEPLOY-25: the record keeps what the deploy did and the revisions
  # the app has run, newest first, each with how it was loaded.
  test "the record says what the deploy did, and which revision it loaded (DEPLOY-23)" do
    running_server()
    tree = front_end_tree()
    build_front_end_with(self())

    {_id, path} = new_worktree()
    work_on_trunk(path)

    Runner.subscribe()
    assert :ok = Runner.start(:reload)
    assert {:ok, message} = await_deploy()
    assert_receive :loaded

    live = head(tree)

    assert %{
             kind: :deploy,
             mode: :reload,
             sha: ^live,
             step: nil,
             started: %DateTime{},
             finished: %DateTime{},
             result: {:ok, ^message},
             steps: steps
           } = Deploy.last_deploy()

    assert Enum.map(steps, & &1.step) == [:merge, :deps, :tests, :packages, :assets, :load]
    assert Enum.all?(steps, &(&1.status == :ok and is_integer(&1.ms)))

    # DEPLOY-25, DEPLOY-17: the revision it loaded is one the app has run, with
    # when and by what, and it is the revision `status/1` reports.
    assert [%{sha: ^live, at: %DateTime{}, by: :deploy, mode: :reload} | _older] =
             Deploy.loaded_revisions()

    assert Deploy.loaded_revision() == live
    assert {:ok, %{loaded: ^live, behind?: false}} = Deploy.status()
  end

  # DEPLOY-23: a record that is not there, or that cannot be read, reads as
  # nothing at all — a page renders it.
  test "a missing or corrupt record reads as nothing (DEPLOY-23)" do
    assert Deploy.last_deploy() == nil
    assert Deploy.loaded_revisions() == []

    File.mkdir_p!(Workspace.data_dir())
    File.write!(Deploy.record_path(), "{ this is not json")

    assert Deploy.last_deploy() == nil
    assert Deploy.loaded_revisions() == []

    # A record a page can read renders; a page never crashes on it.
    assert Deploy.last_deploy() == nil
  end

  # DEPLOY-25: the revisions the app has run are kept, newest first, so one it
  # has run and no longer is can still be gone back to (DEPLOY-26).
  test "the revisions the app has run are kept, newest first (DEPLOY-25)", %{tree: tree} do
    running_server()
    {_id, path} = new_worktree()

    work_on_trunk(path)
    assert {:ok, _message} = hot_reload_untested()
    assert_receive :loaded
    first = head(tree)

    work_on_trunk(path)
    assert {:ok, _message} = hot_reload_untested()
    assert_receive :loaded
    second = head(tree)

    assert second != first

    assert [
             %{sha: ^second, by: :deploy, mode: :reload},
             %{sha: ^first, by: :deploy, mode: :reload}
           ] =
             Deploy.loaded_revisions()

    # The newest is what the app reports it is running (DEPLOY-17).
    assert Deploy.loaded_revision() == second
    assert {:ok, %{loaded: ^second}} = Deploy.status()

    # And loading the same revision again does not list it twice, and keeps the
    # time it was first loaded, so a load that brought nothing new (DEPLOY-20)
    # leaves what the last deploy brought reading as that deploy's (DEPLOY-25,
    # DASH-14).
    assert [%{sha: ^second, at: loaded} | _rest] = Deploy.loaded_revisions()
    assert {:ok, _message} = Deploy.hot_reload()
    assert_receive :loaded

    assert [%{sha: ^second, at: ^loaded}, %{sha: ^first, at: first_loaded}] =
             Deploy.loaded_revisions()

    assert first_loaded != loaded
    assert {:ok, %{commits: commits, at: ^loaded, before: before}} = Deploy.changes()
    assert [%{sha: ^second}] = commits
    assert before == String.slice(first, 0, 7)
  end

  ## Helpers

  # A module compiled into `ebin` and loaded, the way the tree's own compile
  # leaves one (HOT-11). Returns the module and the path of its beam file.
  defp scratch_module(ebin, name) do
    module = Module.concat([__MODULE__, name])

    [{^module, beam}] =
      Code.compile_string("""
      defmodule #{inspect(module)} do
        def name, do: :#{Macro.underscore(name)}
      end
      """)

    path = Path.join(ebin, "#{module}.beam")
    File.write!(path, beam)
    {module, path}
  end

  defp await_status(id, status), do: assert_receive({:agent, ^id, {:status, ^status}}, 30_000)

  # Waits until the chat is idle, for a test that subscribes after its turn may
  # already have ended.
  defp await_idle(id, tries \\ 1000)

  defp await_idle(_id, 0), do: flunk("the chat never went idle")

  defp await_idle(id, tries) do
    if Agent.snapshot(id).status == :idle do
      :ok
    else
      Process.sleep(20)
      await_idle(id, tries - 1)
    end
  end

  # Scripted turns for a parent and its children: they run at the same time and
  # share FakeLLM's single queue, so each turn decides from the request which
  # chat it answers (SUBTASK-28).
  defp router(parent_turn, child_turn) do
    fn request, _on_event ->
      if "spawn_task" in Enum.map(request.tools, & &1.name),
        do: parent_turn.(request),
        else: child_turn.(request)
    end
  end

  defp queue(turn, times \\ 12), do: for(_ <- 1..times, do: FakeLLM.push(turn))

  defp reply(blocks) do
    message = FakeLLM.assistant(blocks)
    stop = if Elia.LLM.Message.tool_calls(message) == [], do: :end_turn, else: :tool_use

    {:ok, %{message: message, stop_reason: stop, model: "fake", usage: %{}}}
  end

  defp after_tools?(request), do: match?(%Message{role: :tool}, List.last(request.messages))

  defp results(%{messages: messages}) do
    names =
      for %Message{role: :assistant} = message <- messages,
          call <- Elia.LLM.Message.tool_calls(message),
          into: %{},
          do: {call.id, call.name}

    for %Message{role: :tool} = message <- messages,
        result <- message.content,
        do: {names[result.tool_call_id], result.content, result.is_error}
  end

  defp counts(request, name),
    do: Enum.count(results(request), fn {tool, _content, _error} -> tool == name end)

  # The `task_id` of the first `spawn_task` call in the turn's history.
  defp spawned(request) do
    request
    |> results()
    |> Enum.find_value(fn
      {"spawn_task", content, false} -> Jason.decode!(content)["task_id"]
      _result -> nil
    end)
  end

  defp restart_untested(opts \\ []),
    do: Deploy.restart(Workspace.runtime_root(), Keyword.put(opts, :skip_tests, true))

  # The host allows the jail for the duration of the test (ISOL-20). The suite
  # runs unjailed by default (config/test.exs), so a test that needs the jail
  # turns it on for itself, as a chat's tool call does (ISOL-1).
  defp with_jail(opts \\ [], fun) do
    previous = Application.get_env(:elia, Elia.Shell)
    Application.put_env(:elia, Elia.Shell, Keyword.merge([jail: true], opts))
    on_exit(fn -> Application.put_env(:elia, Elia.Shell, previous) end)
    fun.()
  end

  defp session_json(id, name, index) do
    %{messages: Agent.snapshot(id).messages}
    |> results()
    |> Enum.filter(fn {tool, _content, _error} -> tool == name end)
    |> Enum.at(index)
    |> then(&Jason.decode!(&1 |> elem(1)))
  end
end
