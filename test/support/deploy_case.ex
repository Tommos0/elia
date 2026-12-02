defmodule Elia.DeployCase do
  @moduledoc """
  The case the deploy tests share: the live tree each of them works in, and the
  helpers more than one of the three deploy files needs.

  The tests are cut by subject — what a deploy is (`Elia.DeploymentTest`), the
  steps it takes (`Elia.DeploymentStepsTest`) and going back to a revision
  (`Elia.DeploymentRollbackTest`) — so `bin/test` can spread them over its
  parallel partitions.
  """

  use ExUnit.CaseTemplate

  # `use ExUnit.CaseTemplate` imports `ExUnit.Callbacks` — `setup`, `on_exit`,
  # `start_supervised!` — and the assertions are here so a helper can wait for
  # what a deploy reported the way a test does.
  import ExUnit.Assertions

  alias Elia.{Agent, Deploy, FakeLLM, LiveTree, Projects, Store, Workspace}
  alias Elia.Deploy.Runner

  using do
    quote do
      use ExUnit.Case, async: false

      @moduletag timeout: 120_000

      import Elia.DeployCase
    end
  end

  # Each test gets its own live tree: a tiny git repo on branch `live`, with a
  # `master` trunk and a one-module Mix project, so a deploy's `mix test` runs
  # for real in it (DEPLOY-5, DEPLOY-14).
  setup do
    tree = LiveTree.create()
    previous = Application.get_env(:elia, :runtime_root)
    Application.put_env(:elia, :runtime_root, tree)
    start_supervised!(FakeLLM)

    # DEPLOY-16: the runner belongs to Elia's application and every case here
    # shares it, so a case starts with no operation in flight and no result.
    settle_runner()

    on_exit(fn ->
      LiveTree.remove(tree)

      if previous,
        do: Application.put_env(:elia, :runtime_root, previous),
        else: Application.delete_env(:elia, :runtime_root)
    end)

    %{tree: tree}
  end

  ## Helpers

  def head(dir), do: LiveTree.head(dir)
  def branch(dir), do: LiveTree.branch(dir)
  def commit(dir, message), do: LiveTree.commit(dir, message)
  def chat_work!(path), do: LiveTree.work!(path)
  def git(dir, args), do: LiveTree.git(dir, args)
  def trunk(dir), do: LiveTree.sha(dir, LiveTree.trunk())

  # A change made on a chat's worktree and merged into the trunk the way its
  # agent does when the work is done (DEPLOY-13).
  def work_on_trunk(path) do
    file = chat_work!(path)
    LiveTree.push_to_trunk(path)
    file
  end

  # DEPLOY-28: the worktree a chat makes for itself inside the live tree — the
  # harness makes none — removed again at the end of the test.
  def new_worktree do
    id = Agent.new_id()
    path = LiveTree.worktree(Workspace.runtime_root(), id)
    on_exit(fn -> File.rm_rf!(path) end)
    {id, path}
  end

  # DEPLOY-1: a chat in Elia's own project works in the live tree itself — the
  # harness makes no worktree for it, so its commands and its `mix test` run
  # there, and a chat that changes code makes itself a worktree first (DEPLOY-28).
  def chat(project \\ Projects.harness()) do
    id = Agent.new_id()

    {:ok, pid} =
      Agent.ensure_started(id,
        project: project,
        loop_opts: [llm: %{provider: FakeLLM}],
        # APPR-14: a new chat auto-approves every tool; these chats ask, since
        # the tests approve each spawn.
        auto_approve: []
      )

    Agent.subscribe(id)
    on_exit(fn -> stop_session(id) end)
    _ = pid
    id
  end

  # PROJ-12, DEPLOY-1: the workspace root the chat's session resolved — its
  # project's folder, with nothing made for it.
  def session_workspace(id) do
    [{pid, _}] = Registry.lookup(Elia.Agent.Registry, id)
    :sys.get_state(pid).workspace
  end

  def stop_session(id) do
    for {pid, _} <- Registry.lookup(Elia.Agent.Registry, id),
        do: DynamicSupervisor.terminate_child(Elia.Agent.Supervisor, pid)

    Store.delete(id)
  end

  # The running server, as far as a deploy can tell: the endpoint's code
  # reloader is on (HOT-2, HOT-7; the suite turns it off, config/test.exs), and
  # loading a deploy is a message to the test instead of a real recompile, which
  # would rebuild Elia's own endpoint inside the test run (HOT-5).
  def running_server(test_pid \\ self()) do
    endpoint = Application.get_env(:elia, EliaWeb.Endpoint)
    deploy = Application.get_env(:elia, Elia.Deploy, [])

    Application.put_env(:elia, EliaWeb.Endpoint, Keyword.put(endpoint, :code_reloader, true))

    Application.put_env(
      :elia,
      Elia.Deploy,
      Keyword.put(deploy, :load, fn _endpoint ->
        send(test_pid, :loaded)
        :ok
      end)
    )

    on_exit(fn ->
      Application.put_env(:elia, EliaWeb.Endpoint, endpoint)
      Application.put_env(:elia, Elia.Deploy, deploy)
    end)
  end

  # How the server stops for a restart (RESTART-1): a message to the test, not
  # the end of the test run.
  def stop_server_with(test_pid) do
    deploy = Application.get_env(:elia, Elia.Deploy, [])

    Application.put_env(
      :elia,
      Elia.Deploy,
      Keyword.put(deploy, :stop, &send(test_pid, {:stop, &1}))
    )

    on_exit(fn -> Application.put_env(:elia, Elia.Deploy, deploy) end)
  end

  ## Deploying without the suite (DEPLOY-40)

  # DEPLOY-40: a deploy asked to leave the live tree's suite out. It is the same
  # deploy in every other respect — it merges, fetches the trunk's dependencies,
  # makes the front end current and loads — so a test whose subject is one of
  # those, and not the suite step itself, asks for this instead of paying for a
  # real `mix test` in its throwaway tree. That a deploy really runs the suite is
  # still asserted, by the tests whose subject *is* it: the merge the suite holds
  # up and the merge a failing one refuses (DEPLOY-5, DEPLOY-40), the dependency
  # fetch that stops before it (DEPLOY-18), the front end a failed suite leaves
  # unbuilt (DEPLOY-19), the step and the record entry the suite's own step
  # appears in (DEPLOY-21, DEPLOY-23), and the jailed run in the live tree
  # (ISOL-14).
  def deploy_untested(opts \\ []),
    do: Deploy.deploy(Workspace.runtime_root(), Keyword.put(opts, :skip_tests, true))

  def hot_reload_untested(opts \\ []),
    do: Deploy.hot_reload(Workspace.runtime_root(), Keyword.put(opts, :skip_tests, true))

  ## The steps, the record and going back (DEPLOY-21 to DEPLOY-26)

  # A case starts with no operation in flight: wait out one a failed case may
  # have left behind (DEPLOY-16), then forget the last result. It subscribes
  # only when there is one to wait for, since a second subscription would make
  # every event arrive twice.
  def settle_runner(timeout \\ 120_000) do
    if Runner.running() do
      Runner.subscribe()
      assert_receive {:deploy_finished, _}, timeout
    end

    Runner.reset()
    :ok
  end

  # The operation started in the runner ending (DEPLOY-15): what it returned.
  def await_deploy(timeout \\ 120_000) do
    assert_receive {:deploy_finished, %{result: result}}, timeout
    result
  end

  # The steps the runner reported, in the order it reported them (DEPLOY-21).
  def deploy_progress do
    {:messages, messages} = Process.info(self(), :messages)
    for {:deploy_progress, %{step: step, phase: phase}} <- messages, do: {step, phase}
  end

  # A live tree with a front end (DEPLOY-19, DEPLOY-24): an `assets/package.json`
  # and the bundle a browser loads, committed with the tree, so a deploy's own
  # front-end steps run — stubbed here, since a test installs no Node packages.
  def front_end_tree do
    tree = LiveTree.create(front_end: true)
    Application.put_env(:elia, :runtime_root, tree)
    on_exit(fn -> LiveTree.remove(tree) end)
    tree
  end

  # The front-end step of an operation: the two things it does are seams, like
  # the whole of it (`config :elia, Elia.Deploy, packages: fun, assets: fun`).
  def stub_step(name, fun) do
    deploy = Application.get_env(:elia, Elia.Deploy, [])
    Application.put_env(:elia, Elia.Deploy, Keyword.put(deploy, name, fun))
    on_exit(fn -> Application.put_env(:elia, Elia.Deploy, deploy) end)
  end

  def staged(root, file), do: Path.join([root, "priv/static/assets/.staging", file])

  # The build step's stand-in (DEPLOY-31): what a real build writes — those two
  # entry points, inside the staging directory — since that is what the deploy
  # checks and then promotes (DEPLOY-24, DEPLOY-32).
  def staged_build(root, js \\ "// built\n", css \\ "body {}\n") do
    for {file, content} <- [{"js/app.js", js}, {"css/app.css", css}] do
      path = staged(root, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end

    {:ok, ""}
  end

  # DEPLOY-33, RESTART-12: a server something outside the VM would bring back —
  # what `bin/serve` marks, and so what a restart is offered on.
  def supervised do
    previous = System.get_env("ELIA_SUPERVISED")
    System.put_env("ELIA_SUPERVISED", "1")

    on_exit(fn ->
      if previous,
        do: System.put_env("ELIA_SUPERVISED", previous),
        else: System.delete_env("ELIA_SUPERVISED")
    end)
  end

  # A front end that installs and builds, telling the test it ran: the build
  # stages the bundle the deploy checks and promotes (DEPLOY-24, DEPLOY-31,
  # DEPLOY-32).
  def build_front_end_with(test_pid) do
    stub_step(:packages, fn root ->
      send(test_pid, {:packages, root})
      {:ok, ""}
    end)

    stub_step(:assets, fn root ->
      send(test_pid, {:assets, root})
      staged_build(root)
    end)
  end
end
