defmodule Elia.AutoApproveTest do
  use ExUnit.Case, async: false

  alias Elia.{Agent, FakeLLM, Store}
  alias Elia.LLM.Message

  # APPR-13, APPR-14: every tool that can need approval in Elia's own project
  # (APPR-7): the shell, a sub-task, and a terminal started or typed into
  # (TERM-25, TERM-32).
  @approvable ~w(shell spawn_task terminal_send terminal_start)

  setup do
    start_supervised!(FakeLLM)
    id = Agent.new_id()
    # APPR-14: a new chat auto-approves everything, so this chat is started with
    # an empty set — it is the one that asks.
    {:ok, pid} = Agent.ensure_started(id, auto_approve: [])
    Agent.subscribe(id)

    on_exit(fn ->
      DynamicSupervisor.terminate_child(Elia.Agent.Supervisor, pid)
      Store.delete(id)
    end)

    %{id: id}
  end

  # APPR-14, APPR-8, APPR-10, STORE-14
  test "a new chat starts with every tool that can need approval auto-approved" do
    id = Agent.new_id()
    {:ok, pid} = Agent.ensure_started(id)

    on_exit(fn ->
      DynamicSupervisor.terminate_child(Elia.Agent.Supervisor, pid)
      Store.delete(id)
    end)

    Agent.subscribe(id)
    assert %{settings: %{auto_approve: @approvable}, messages: []} = Agent.snapshot(id)

    FakeLLM.push(FakeLLM.assistant([shell_call("c1", "echo default")]))
    FakeLLM.push(FakeLLM.assistant([Message.text("Done.")]))

    :ok = Agent.send_message(id, "run it")
    assert_receive {:agent, ^id, {:tool_status, "c1", :approved}}, 5000
    await_status(id, :idle)

    refute_received {:agent, ^id, {:status, :awaiting_approval}}
    refute_received {:agent, ^id, {:tool_status, "c1", :awaiting_approval}}

    # The set the chat started with is saved with its first message (APPR-12).
    assert Store.load_auto_approve(id) == @approvable
  end

  # APPR-14, STORE-15: a chat that already has messages is not loosened.
  test "a chat that has messages keeps the set its file holds" do
    plain = Agent.new_id()
    :ok = Store.save(plain, [Message.user("hi")])
    {:ok, plain_pid} = Agent.ensure_started(plain)

    saved = Agent.new_id()
    :ok = Store.save(saved, [Message.user("hi")], auto_approve: ["shell"])
    {:ok, saved_pid} = Agent.ensure_started(saved)

    on_exit(fn ->
      for {pid, id} <- [{plain_pid, plain}, {saved_pid, saved}] do
        DynamicSupervisor.terminate_child(Elia.Agent.Supervisor, pid)
        Store.delete(id)
      end
    end)

    assert %{settings: %{auto_approve: []}} = Agent.snapshot(plain)
    assert %{settings: %{auto_approve: ["shell"]}} = Agent.snapshot(saved)
  end

  # APPR-14, FOLDER-8: the default set is worked out from the project's skills,
  # so a folder skill's script tool — which always needs approval, because the
  # agent can write it without approval — is in it.
  test "the default set includes a folder skill's script tools" do
    dir = Path.join(Elia.Workspace.skills_dir(), "defaulter")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "SKILL.md"),
      "---\nname: defaulter\ndescription: Defaults\n---\nUse it.\n"
    )

    File.write!(
      Path.join(dir, "tools.json"),
      ~s([{"name": "default_greet", "description": "Say hi", "command": "echo hi",
      "input_schema": {"type": "object", "properties": {}}}])
    )

    id = Agent.new_id()
    {:ok, pid} = Agent.ensure_started(id)
    on_exit(fn -> DynamicSupervisor.terminate_child(Elia.Agent.Supervisor, pid) end)

    assert "default_greet" in Agent.snapshot(id).settings.auto_approve
  after
    File.rm_rf!(Path.join(Elia.Workspace.skills_dir(), "defaulter"))
    Elia.Skills.reload()
  end

  defp await_status(id, status), do: assert_receive({:agent, ^id, {:status, ^status}}, 5000)

  # A chat whose skills are the project's plus one tool of `approval` (APPR-1)
  # that returns `result` when it runs — for the tests whose subject is
  # auto-approval rather than the tool (APPR-8 to APPR-11). It starts with an
  # empty set, as the module's own chat does, so each test turns on what it
  # means to.
  defp start_with_tool(id, name, approval, result) do
    {project, _errors} = Elia.Skills.for_project(nil)

    tool = %Elia.Tool{
      name: name,
      description: "A test tool",
      input_schema: %{"type" => "object", "properties" => %{}},
      approval: approval,
      run: fn _input, _ctx -> result end
    }

    skill = %Elia.Skill{
      name: "test_tool",
      description: "A test tool",
      instructions: "Use the `#{name}` tool.",
      tools: [tool]
    }

    {:ok, pid} =
      Agent.ensure_started(id, loop_opts: [skills: [skill | project]], auto_approve: [])

    on_exit(fn ->
      DynamicSupervisor.terminate_child(Elia.Agent.Supervisor, pid)
      Store.delete(id)
    end)

    Agent.subscribe(id)
    pid
  end

  defp shell_call(call_id, command),
    do: FakeLLM.tool_call(call_id, "shell", %{"command" => command})

  defp tool_result(request, call_id) do
    request.messages
    |> Enum.filter(&(&1.role == :tool))
    |> Enum.flat_map(& &1.content)
    |> Enum.find(&(&1.tool_call_id == call_id))
  end

  # APPR-8, APPR-10
  test "an auto-approved tool runs without asking", %{id: id} do
    :ok = Agent.set_auto_approve(id, "shell", true)

    FakeLLM.push(FakeLLM.assistant([shell_call("c1", "echo auto")]))
    FakeLLM.push(FakeLLM.assistant([Message.text("Done.")]))

    :ok = Agent.send_message(id, "run it")
    assert_receive {:agent, ^id, {:tool_status, "c1", :approved}}, 5000
    await_status(id, :idle)

    refute_received {:agent, ^id, {:status, :awaiting_approval}}
    refute_received {:agent, ^id, {:tool_status, "c1", :awaiting_approval}}

    [_, second] = FakeLLM.requests()
    assert %{is_error: false, content: content} = tool_result(second, "c1")
    assert content =~ "auto\n"
  end

  # APPR-8
  test "a tool that is not auto-approved still asks", %{id: id} do
    :ok = Agent.set_auto_approve(id, "spawn_task", true)

    FakeLLM.push(FakeLLM.assistant([shell_call("c1", "echo ask")]))
    FakeLLM.push(FakeLLM.assistant([Message.text("Done.")]))

    :ok = Agent.send_message(id, "run it")
    await_status(id, :awaiting_approval)
    :ok = Agent.deny(id, "c1")
    await_status(id, :idle)
  end

  # APPR-19, ISOL-32: auto-approval never covers a call whose request is what
  # turns a jail off, however its tool is switched — that one is the user's to
  # decide. One would have been built here: the host's switch on (the suite runs
  # with it off, config/test.exs) and bubblewrap there to build it (ISOL-12), so
  # the test is skipped where there is none.
  @tag skip: if(Elia.Shell.available?(), do: false, else: "bubblewrap is not installed")
  test "a call that asks for no jail waits even where its tool is auto-approved", %{id: id} do
    previous = Application.get_env(:elia, Elia.Shell)
    Application.put_env(:elia, Elia.Shell, jail: true)
    on_exit(fn -> Application.put_env(:elia, Elia.Shell, previous) end)

    :ok = Agent.set_auto_approve(id, "shell", true)

    FakeLLM.push(
      FakeLLM.assistant([
        FakeLLM.tool_call("c1", "shell", %{"command" => "echo hi", "jail" => false})
      ])
    )

    FakeLLM.push(FakeLLM.assistant([Message.text("Done.")]))

    :ok = Agent.send_message(id, "run it")
    await_status(id, :awaiting_approval)
    assert_receive {:agent, ^id, {:tool_status, "c1", :awaiting_approval}}, 5000

    :ok = Agent.approve(id, "c1")
    await_status(id, :idle)

    [_, second] = FakeLLM.requests()
    assert %{is_error: false, content: content} = tool_result(second, "c1")
    assert content =~ "[jail: off at this call's request]"
    assert content =~ "hi"
  end

  # APPR-8, ISOL-32, ISOL-12, ISOL-20: where no jail was being built anyway —
  # the suite's own host switch is off (config/test.exs), as a machine without
  # bubblewrap has it — a call that asks for no jail asks for nothing new, so
  # the chat's auto-approval covers it like any other call.
  test "a call that asks for no jail is an ordinary one where no jail would be built",
       %{id: id} do
    :ok = Agent.set_auto_approve(id, "shell", true)

    FakeLLM.push(
      FakeLLM.assistant([
        FakeLLM.tool_call("c1", "shell", %{"command" => "echo hi", "jail" => false})
      ])
    )

    FakeLLM.push(FakeLLM.assistant([Message.text("Done.")]))

    :ok = Agent.send_message(id, "run it")
    assert_receive {:agent, ^id, {:tool_status, "c1", :approved}}, 5000
    await_status(id, :idle)

    refute_received {:agent, ^id, {:status, :awaiting_approval}}
    refute_received {:agent, ^id, {:tool_status, "c1", :awaiting_approval}}

    [_, second] = FakeLLM.requests()
    assert %{is_error: false, content: content} = tool_result(second, "c1")
    assert content =~ "hi"

    # ISOL-33: and it adds no notice, having had no jail to turn off.
    refute content =~ "jail: off at this call's request"
  end

  # APPR-9, APPR-2: auto-approval only replaces the user's decision — a call the
  # tool's own policy denies doesn't run and is refused with the policy's reason
  # as its result, however the tool is switched.
  test "auto-approval does not override a policy denial" do
    id = Agent.new_id()

    start_with_tool(
      id,
      "guarded_write",
      fn _input, _ctx -> {:deny, "that path is protected"} end,
      {:ok, "written"}
    )

    :ok = Agent.set_auto_approve(id, "guarded_write", true)

    FakeLLM.push(FakeLLM.assistant([FakeLLM.tool_call("w1", "guarded_write", %{})]))
    FakeLLM.push(FakeLLM.assistant([Message.text("Refused.")]))

    :ok = Agent.send_message(id, "write it")
    await_status(id, :idle)

    refute_received {:agent, ^id, {:status, :awaiting_approval}}
    refute_received {:agent, ^id, {:tool_status, "w1", :approved}}

    [_, second] = FakeLLM.requests()
    assert %{is_error: true, content: content} = tool_result(second, "w1")
    assert content =~ "that path is protected"
  end

  # APPR-10
  test "the remaining calls still wait when only some are auto-approved" do
    id = Agent.new_id()
    start_with_tool(id, "waits", :required, {:ok, "ran"})
    :ok = Agent.set_auto_approve(id, "shell", true)

    FakeLLM.push(
      FakeLLM.assistant([
        shell_call("c1", "echo one"),
        FakeLLM.tool_call("r1", "waits", %{})
      ])
    )

    FakeLLM.push(FakeLLM.assistant([Message.text("Done.")]))

    :ok = Agent.send_message(id, "go")
    await_status(id, :awaiting_approval)

    assert %{tool_status: %{"c1" => :approved, "r1" => :awaiting_approval}} =
             Agent.snapshot(id)

    :ok = Agent.approve(id, "r1")
    await_status(id, :idle)

    [_, second] = FakeLLM.requests()
    assert %{is_error: false} = tool_result(second, "c1")
    assert %{is_error: false, content: "ran"} = tool_result(second, "r1")
  end

  # APPR-11
  test "turning auto-approval on approves that tool's pending calls" do
    id = Agent.new_id()
    start_with_tool(id, "waits", :required, {:ok, "ran"})

    FakeLLM.push(
      FakeLLM.assistant([
        shell_call("c1", "echo one"),
        shell_call("c2", "echo two"),
        FakeLLM.tool_call("r1", "waits", %{})
      ])
    )

    FakeLLM.push(FakeLLM.assistant([Message.text("Done.")]))

    :ok = Agent.send_message(id, "go")
    await_status(id, :awaiting_approval)

    :ok = Agent.set_auto_approve(id, "shell", true)

    assert %{
             status: :awaiting_approval,
             tool_status: %{"c1" => :approved, "c2" => :approved, "r1" => :awaiting_approval}
           } = Agent.snapshot(id)

    :ok = Agent.approve(id, "r1")
    await_status(id, :idle)
  end

  # APPR-11
  test "switching a tool on for the last pending call releases the step", %{id: id} do
    FakeLLM.push(FakeLLM.assistant([shell_call("c1", "echo only")]))
    FakeLLM.push(FakeLLM.assistant([Message.text("Done.")]))

    :ok = Agent.send_message(id, "go")
    await_status(id, :awaiting_approval)
    :ok = Agent.set_auto_approve(id, "shell", true)
    await_status(id, :idle)

    [_, second] = FakeLLM.requests()
    assert %{is_error: false, content: content} = tool_result(second, "c1")
    assert content =~ "only\n"
  end

  # APPR-11
  test "turning auto-approval off makes later calls ask again", %{id: id} do
    :ok = Agent.set_auto_approve(id, "shell", true)
    :ok = Agent.set_auto_approve(id, "shell", false)

    FakeLLM.push(FakeLLM.assistant([shell_call("c1", "echo again")]))
    FakeLLM.push(FakeLLM.assistant([Message.text("Done.")]))

    :ok = Agent.send_message(id, "go")
    await_status(id, :awaiting_approval)
    :ok = Agent.approve(id, "c1")
    await_status(id, :idle)
  end

  # APPR-13
  test "only tools that can need approval can be switched on", %{id: id} do
    assert {:error, :not_approvable} = Agent.set_auto_approve(id, "reload_skills", true)
    assert {:error, :not_approvable} = Agent.set_auto_approve(id, "no_such_tool", true)
    assert :ok = Agent.set_auto_approve(id, "spawn_task", true)
    assert %{settings: %{auto_approve: ["spawn_task"]}} = Agent.snapshot(id)

    # A name that is already on can always be turned off.
    assert :ok = Agent.set_auto_approve(id, "spawn_task", false)
    assert %{settings: %{auto_approve: []}} = Agent.snapshot(id)
  end

  # SESS-6, SESS-7, SESS-16, SESS-41
  test "changes are broadcast and shown in the snapshot, sorted", %{id: id} do
    assert %{settings: %{auto_approve: []}} = Agent.snapshot(id)

    :ok = Agent.set_auto_approve(id, "shell", true)
    assert_receive {:agent, ^id, {:settings, %{auto_approve: ["shell"]}}}
    :ok = Agent.set_auto_approve(id, "spawn_task", true)
    assert_receive {:agent, ^id, {:settings, %{auto_approve: ["shell", "spawn_task"]}}}
    :ok = Agent.set_auto_approve(id, "shell", false)
    assert_receive {:agent, ^id, {:settings, %{auto_approve: ["spawn_task"]}}}

    assert %{settings: %{auto_approve: ["spawn_task"]}} = Agent.snapshot(id)
  end

  # APPR-12, SESS-16, STORE-14, STORE-15
  test "the set is per chat and survives a restart", %{id: id} do
    other = Agent.new_id()
    # APPR-14: the other chat is started with its own (empty) set.
    {:ok, other_pid} = Agent.ensure_started(other, auto_approve: [])
    on_exit(fn -> DynamicSupervisor.terminate_child(Elia.Agent.Supervisor, other_pid) end)

    FakeLLM.push(FakeLLM.assistant([Message.text("Hi.")]))
    :ok = Agent.send_message(id, "hello")
    await_status(id, :idle)

    :ok = Agent.set_auto_approve(id, "shell", true)
    assert Store.load_auto_approve(id) == ["shell"]
    assert %{settings: %{auto_approve: []}} = Agent.snapshot(other)

    [{pid, _}] = Registry.lookup(Elia.Agent.Registry, id)
    ref = Process.monitor(pid)
    DynamicSupervisor.terminate_child(Elia.Agent.Supervisor, pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}

    {:ok, _} = Agent.ensure_started(id)
    assert %{settings: %{auto_approve: ["shell"]}} = Agent.snapshot(id)

    :ok = Agent.set_auto_approve(id, "shell", false)
    assert Store.load_auto_approve(id) == []
  end

  # SESS-16: an empty chat isn't written to disk
  test "switching a tool on in an empty chat writes nothing", %{id: id} do
    :ok = Agent.set_auto_approve(id, "shell", true)
    assert Store.load_auto_approve(id) == []
    refute File.exists?(Path.join(Store.dir(), id <> ".term"))
  end

  # SESS-15, SESS-41
  test "a session with state from before the one settings map existed is upgraded", %{id: id} do
    [{pid, _}] = Registry.lookup(Elia.Agent.Registry, id)
    :sys.replace_state(pid, &Map.delete(&1, :settings))

    # APPR-14: the upgrade works out the default for a chat that is still new.
    assert %{settings: %{auto_approve: @approvable}, messages: []} = Agent.snapshot(id)
  end

  # SESS-15
  test "upgrading keeps the settings the state already has" do
    id = Agent.new_id()
    {:ok, pid} = Agent.ensure_started(id, auto_approve: [])
    on_exit(fn -> DynamicSupervisor.terminate_child(Elia.Agent.Supervisor, pid) end)
    selection = %{provider: "openrouter", model: "vendor/m", name: "Vendor M"}

    # A state from before the one map: its five settings are fields of their own
    # (SESS-15, SESS-41).
    :sys.replace_state(pid, fn state ->
      state
      |> Map.delete(:settings)
      |> Map.put(:selection, selection)
      |> Map.put(:jail, false)
      |> Map.put(:effort, "low")
      |> Map.put(:limits, %{max_steps: 9, max_minutes: nil, max_tokens: nil, pause_on_limit: true})
      |> Map.put(:auto_approve, MapSet.new(["shell"]))
    end)

    assert %{
             settings: %{
               model: ^selection,
               jail: false,
               effort: "low",
               limits: %{max_steps: 9},
               auto_approve: ["shell"]
             }
           } = Agent.snapshot(id)
  end
end
