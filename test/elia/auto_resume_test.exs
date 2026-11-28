defmodule Elia.AutoResumeTest do
  use ExUnit.Case, async: false

  alias Elia.{Agent, FakeLLM, Store, Skills.Tasks}
  alias Elia.LLM.Message

  @moduletag timeout: 120_000

  setup do
    root = Elia.Workspace.root()
    File.write!(Path.join(root, ".gitignore"), "/.elia/\n")
    {_, 0} = git(["add", "-A"])
    {_, 0} = git(["commit", "-q", "--allow-empty", "-m", "start"])

    # SUITE-10: the boot scan reads a store of this test's own, so it resumes
    # only the chats this test saved and never one another test left behind in
    # the store the suite shares. The workspace stays the shared scratch one:
    # only Elia's data (PROJ-13) moves.
    shared = Elia.Workspace.runtime_root()
    data = Path.join(System.tmp_dir!(), "elia-resume-#{System.unique_integer([:positive])}")
    File.mkdir_p!(data)
    previous = Application.get_env(:elia, :runtime_root)
    Application.put_env(:elia, :runtime_root, data)

    start_supervised!(FakeLLM)

    on_exit(fn ->
      File.rm(Path.join(root, ".gitignore"))
      git(["update-ref", "-d", "HEAD"])
      git(["rm", "-r", "--cached", "-q", "-f", "."])

      if previous do
        Application.put_env(:elia, :runtime_root, previous)
      else
        Application.delete_env(:elia, :runtime_root)
      end

      File.rm_rf(data)
    end)

    %{shared_root: shared}
  end

  ## Helpers

  # RESUME-6: the suite's own boot resumes nothing, so a test that covers a
  # resume turns it on for itself.
  defp resume_on do
    Application.put_env(:elia, Elia.Agent.Resumer, enabled: true)
    on_exit(fn -> Application.put_env(:elia, Elia.Agent.Resumer, enabled: false) end)
  end

  defp stop_session(id) do
    for {pid, _} <- Registry.lookup(Elia.Agent.Registry, id),
        do: DynamicSupervisor.terminate_child(Elia.Agent.Supervisor, pid)

    :ok
  end

  defp await_status(id, status), do: assert_receive({:agent, ^id, {:status, ^status}}, 20_000)

  defp await_task_result(id, tries \\ 250) do
    case Store.load_task(id) do
      %{result: %{} = result} ->
        result

      _ ->
        if tries == 0 do
          flunk("the task #{id} never ended with a result")
        else
          Process.sleep(20)
          await_task_result(id, tries - 1)
        end
    end
  end

  defp listed(id), do: Enum.find(Store.list(1000), &(&1.id == id)) || %{}

  # STORE-30: what the chat's file holds, read without the app — which the
  # restart below stops — in the shape `Elia.Store` writes it.
  defp saved(id) do
    :erlang.binary_to_term(File.read!(Path.join(Store.dir(), id <> ".term")), [:safe])
  end

  # SESS-12: the notice a session writes when the task its turn runs in dies.
  defp crash?(%Message{} = message), do: Message.text_content(message) =~ "The harness crashed"

  # DEPLOY-7: a restart stops the app and starts it again. The suite's own app is
  # the one stopped, which is why this file is not async — and why the app is
  # started again even when the test fails.
  defp restart_app do
    :ok = Application.stop(:elia)
    {:ok, _apps} = Application.ensure_all_started(:elia)

    on_exit(fn ->
      if Process.whereis(Elia.Supervisor) == nil, do: Application.ensure_all_started(:elia)
    end)
  end

  # The turn is running: its task is alive and inside the model call, which is
  # where a restart finds it. Read from the snapshot rather than from a
  # subscription, which would link this process to the app's PubSub (SESS-19) and
  # so to the app the restart below stops.
  defp await_running(id, tries \\ 500)

  defp await_running(_id, 0), do: flunk("the turn never started")

  defp await_running(id, tries) do
    if Agent.snapshot(id).status == :running do
      :ok
    else
      Process.sleep(10)
      await_running(id, tries - 1)
    end
  end

  # The turn's task is inside the model call, which is where a restart finds it.
  defp await_request(tries \\ 500)

  defp await_request(0), do: flunk("the model was never called")

  defp await_request(tries) do
    if FakeLLM.requests() == [] do
      Process.sleep(10)
      await_request(tries - 1)
    else
      :ok
    end
  end

  # RESUME-1: the boot scan starts the session in its own process, so the test
  # waits for it rather than starting one itself.
  defp await_live(id, tries \\ 500)

  defp await_live(_id, 0), do: false

  defp await_live(id, tries) do
    if Agent.live?(id) do
      true
    else
      Process.sleep(20)
      await_live(id, tries - 1)
    end
  end

  # RESUME-2, RESUME-4: a resumed turn is recorded while it runs (INTR-1) and
  # its record is cleared when it ends, so a chat with no record has finished
  # carrying its turn on.
  defp await_turn_end(id, tries \\ 1000)

  defp await_turn_end(_id, 0), do: flunk("the chat never carried its turn on")

  defp await_turn_end(id, tries) do
    if Store.load_turn(id) == nil do
      :ok
    else
      Process.sleep(20)
      await_turn_end(id, tries - 1)
    end
  end

  # A chat that was running a turn when the app stopped: the record of the turn
  # is still saved with it (STORE-30, INTR-1).
  defp saved_turn(id, messages, opts \\ []) do
    turn = Keyword.get(opts, :turn, %{id: "turn-1", started_at: DateTime.utc_now()})
    :ok = Store.save(id, messages, Keyword.merge([turn: turn], Keyword.drop(opts, [:turn])))
    on_exit(fn -> Store.delete(id) end)
    :ok
  end

  # SUITE-10: saves a chat into the store the suite shares — the one this test's
  # scan must not read — rather than into the store this test's scan runs
  # against.
  defp save_elsewhere(shared_root, id, messages, opts) do
    here = Application.get_env(:elia, :runtime_root)
    Application.put_env(:elia, :runtime_root, shared_root)

    try do
      :ok = Store.save(id, messages, opts)
      dir = Store.dir()
      on_exit(fn -> File.rm(Path.join(dir, id <> ".term")) end)
    after
      if here do
        Application.put_env(:elia, :runtime_root, here)
      else
        Application.delete_env(:elia, :runtime_root)
      end
    end
  end

  defp git(args) do
    System.cmd("git", ["-c", "user.name=T", "-c", "user.email=t@example.com" | args],
      cd: Elia.Workspace.root(),
      stderr_to_stdout: true
    )
  end

  # RESUME-1
  test "the boot scan starts a session for every interrupted chat" do
    resume_on()

    parent = Agent.new_id()
    child = Agent.new_id()
    untouched = Agent.new_id()
    on_exit(fn -> for id <- [parent, child, untouched], do: stop_session(id) end)

    :ok = saved_turn(parent, [Message.user("run it")])

    :ok = saved_turn(child, [Message.user("do it")], task: %{parent_id: parent})

    # A chat whose last turn ended is not started: the record is what the scan
    # goes by (STORE-39).
    :ok = Store.save(untouched, [Message.user("hi")])

    # The parent's resumed turn, so the sessions the scan starts end their turns.
    FakeLLM.push(FakeLLM.assistant([Message.text("Carried on.")]))

    refute Agent.live?(parent)
    refute Agent.live?(child)

    assert :ok = Elia.Agent.Resumer.resume_interrupted()

    assert Agent.live?(parent)
    assert Agent.live?(child)
    refute Agent.live?(untouched)
  end

  # INTR-5, RESUME-1, RESUME-2
  test "a restart leaves the record of a running turn behind, and the next boot resumes it" do
    resume_on()

    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)

    # The turn's model call never comes back, so the turn is in flight while the
    # app goes down; the turn after it is the one the resumed turn makes.
    FakeLLM.push(fn _request, _on_event -> Process.sleep(:infinity) end)
    FakeLLM.push(FakeLLM.assistant([Message.text("Carried on.")]))

    {:ok, _pid} = Agent.ensure_started(id)
    :ok = Agent.send_message(id, "run it")
    :ok = await_running(id)
    await_request()

    # INTR-1, STORE-30: the record of the running turn is in the saved chat.
    assert %{turn: %{id: _}} = saved(id)

    # A restart, the way a deploy stops the app (DEPLOY-7).
    restart_app()

    # INTR-5: the app's shutdown stopped the chat before the task its turn runs
    # in, so the turn was not ended as a crash: the record is still there, and
    # the transcript says nothing about one.
    assert %{turn: %{id: _}} = saved(id)
    refute Enum.any?(saved(id).messages, &crash?/1)

    # RESUME-1, RESUME-2: the boot scan starts the chat's session, which carries
    # the turn on rather than telling the user to send a message.
    assert await_live(id)
    :ok = await_turn_end(id)

    messages = Agent.snapshot(id).messages
    assert Enum.any?(messages, &(Message.text_content(&1) =~ "Carrying on with it"))
    refute Enum.any?(messages, &crash?/1)
    assert messages |> List.last() |> Message.text_content() == "Carried on."

    # RESUME-4: the resumed turn was an ordinary turn, and its record is gone.
    assert Store.load_turn(id) == nil
  end

  # SUITE-10
  test "the scan reads a store of this test's own, so another test's chat is left alone", %{
    shared_root: shared_root
  } do
    resume_on()

    # A chat another test left behind in the store the suite shares, with the
    # turn record a restart leaves on it (STORE-30, INTR-2).
    other = Agent.new_id()
    turn = %{id: "turn-1", started_at: DateTime.utc_now()}
    :ok = save_elsewhere(shared_root, other, [Message.user("left behind")], turn: turn)
    refute Agent.live?(other)

    # SUITE-10: the scan read this test's own store, so the chat got no session
    # and stays interrupted — where a scan of the shared store would have
    # resumed it and started a session that outlives this test.
    assert :ok = Elia.Agent.Resumer.resume_interrupted()
    refute Agent.live?(other)
  end

  # RESUME-1
  test "the scan leaves a chat whose session already runs to that session" do
    resume_on()

    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)
    :ok = saved_turn(id, [Message.user("run it")])
    FakeLLM.push(FakeLLM.assistant([Message.text("Carried on.")]))

    Agent.subscribe(id)
    {:ok, pid} = Agent.ensure_started(id)

    # Its own start already resumed the turn or said why not, so the scan has
    # nothing left to do for it — and must not start a second session.
    assert :ok = Elia.Agent.Resumer.resume_interrupted()
    assert Agent.live?(id)
    assert {:ok, ^pid} = Agent.ensure_started(id)
  end

  # RESUME-6
  test "with automatic resume switched off, nothing is resumed" do
    refute Elia.Agent.Resumer.enabled?()

    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)
    :ok = saved_turn(id, [Message.user("run it")])

    # The boot scan starts nothing at all.
    assert :ok = Elia.Agent.Resumer.resume_interrupted()
    refute Agent.live?(id)

    # RESUME-6, INTR-3: a session that starts for the chat says the app
    # restarted, with no turn carried on.
    Agent.subscribe(id)
    {:ok, _pid} = Agent.ensure_started(id)

    assert_receive {:agent, ^id, {:message, %Message{meta: %{interrupted: true}} = notice}}
    assert Message.text_content(notice) =~ "Send a message to carry on"
    assert %{status: :idle} = Agent.snapshot(id)
    assert Store.load_turn(id) == nil

    resume_on()
    assert Elia.Agent.Resumer.enabled?()
  end

  # RESUME-2, RESUME-3
  test "a session starting for an interrupted chat carries the turn on" do
    resume_on()

    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)

    # The turn had asked for a command and the app stopped before it had a result.
    call = FakeLLM.tool_call("c1", "shell", %{"command" => "echo hi"})
    :ok = saved_turn(id, [Message.user("run it"), FakeLLM.assistant([call])])

    FakeLLM.push(FakeLLM.assistant([Message.text("Carried on.")]))

    Agent.subscribe(id)
    {:ok, _pid} = Agent.ensure_started(id)

    # RESUME-3, UI-73: the notice says the turn carries on, marked as INTR-3's is.
    assert_receive {:agent, ^id,
                    {:message, %Message{meta: %{harness: true, interrupted: true}} = notice}}

    assert Message.text_content(notice) =~ "Carrying on with it"

    await_status(id, :running)
    await_status(id, :idle)

    # The call the restart cut off got its error result first, and the turn then
    # ran on over the history the chat already held.
    assert [
             %Message{role: :user},
             %Message{role: :assistant},
             %Message{role: :tool, content: [result]},
             notice,
             %Message{role: :assistant} = reply
           ] = Agent.snapshot(id).messages

    assert %{tool_call_id: "c1", is_error: true, content: text} = result
    assert text =~ "The app restarted while this tool was running"
    assert Message.text_content(reply) == "Carried on."

    # RESUME-3: the model was sent the notice and the closed call, so it knows
    # what happened to its last turn (STOP-3).
    assert [request] = FakeLLM.requests()

    assert Enum.any?(request.messages, fn message ->
             message.role == :user and Message.text_content(message) =~ "Carrying on with it"
           end)

    # RESUME-4: the resumed turn is an ordinary turn, recorded while it ran and
    # cleared when it ended (INTR-1), and its chat is no longer interrupted.
    assert Store.load_turn(id) == nil
    assert %{interrupted: false} = listed(id)
  end

  # RESUME-4, RESUME-5
  test "a resumed turn is a turn like any other, and its record says it was resumed" do
    resume_on()

    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)
    :ok = saved_turn(id, [Message.user("run it")])

    # The resumed turn asks for a command, so it waits for the user (APPR-2).
    FakeLLM.push(FakeLLM.assistant([FakeLLM.tool_call("c1", "shell", %{"command" => "echo hi"})]))
    FakeLLM.push(FakeLLM.assistant([Message.text("Done.")]))

    Agent.subscribe(id)
    {:ok, _pid} = Agent.ensure_started(id, auto_approve: [])

    await_status(id, :running)
    await_status(id, :awaiting_approval)

    # RESUME-4: the chat is running, and its tool call is put to the user, so
    # every page lists it as that rather than as interrupted (APPR-2, UI-47,
    # UI-59, UI-72, STORE-31).
    assert id in Agent.awaiting_approval()
    assert %{interrupted: false} = listed(id)

    # RESUME-5: the record of the turn says an automatic resume started it.
    assert %{id: turn_id, resumed: true} = Store.load_turn(id)
    assert turn_id =~ id

    :ok = Agent.approve(id, "c1")
    await_status(id, :idle)

    assert Store.load_turn(id) == nil
  end

  # RESUME-5
  test "a turn that was itself resumed is not resumed again" do
    resume_on()

    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)
    turn = %{id: "turn-1", started_at: DateTime.utc_now(), resumed: true}
    :ok = saved_turn(id, [Message.user("run it")], turn: turn)

    Agent.subscribe(id)
    {:ok, _pid} = Agent.ensure_started(id)

    # One automatic resume never follows another, so the chat says the app
    # restarted and the user carries on with a message (INTR-3).
    assert_receive {:agent, ^id, {:message, %Message{meta: %{interrupted: true}} = notice}}
    assert Message.text_content(notice) =~ "Send a message to carry on"
    assert %{status: :idle} = Agent.snapshot(id)
    assert Store.load_turn(id) == nil
  end

  # RESUME-8, RESUME-10
  test "a chat whose turn was paused at a limit comes back paused, not resumed" do
    resume_on()

    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)

    # LIMIT-10: the pause wrote its own message and nothing followed it — the
    # turn was waiting for the user's decision (SESS-27).
    pause = %{
      Message.harness("Step limit reached (100 steps).")
      | meta: %{harness: true, limit: {:steps, 100}}
    }

    turn = %{id: "turn-1", started_at: DateTime.utc_now()}
    :ok = saved_turn(id, [Message.user("run it"), pause], turn: turn)

    Agent.subscribe(id)
    {:ok, _pid} = Agent.ensure_started(id)

    # RESUME-8, RESUME-10: nothing carries the turn on — the decision stays the
    # user's — and the chat comes back paused, with the message the turn had and
    # the page's own banner (UI-57).
    assert_receive {:agent, ^id, {:paused, "Step limit reached (100 steps)."}}, 10_000

    snapshot = Agent.snapshot(id)
    assert snapshot.status == :paused
    assert snapshot.pause == "Step limit reached (100 steps)."
    assert [%Message{role: :user}, %Message{meta: %{limit: {:steps, 100}}}] = snapshot.messages
    assert id in Agent.paused()

    # No INTR-3 notice: a turn waiting for the user is not one the restart cut
    # short in the way that notice describes (RESUME-9), and its record is still
    # the chat's, since the turn is not over (STORE-30).
    refute Enum.any?(snapshot.messages, &Map.get(&1.meta, :interrupted))
    assert Store.load_turn(id) == turn
  end

  # RESUME-9, RESUME-11
  test "a turn whose step was waiting for approval comes back waiting" do
    resume_on()

    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)

    # The turn's last message is the one that asked for the calls, and its record
    # says the step was waiting for the user (RESUME-9, STORE-30).
    calls = [
      FakeLLM.tool_call("c1", "shell", %{"command" => "echo one"}),
      FakeLLM.tool_call("c2", "shell", %{"command" => "echo two"})
    ]

    turn = %{id: "turn-1", started_at: DateTime.utc_now(), awaiting: true}
    :ok = saved_turn(id, [Message.user("run it"), FakeLLM.assistant(calls)], turn: turn)

    Agent.subscribe(id)
    {:ok, _pid} = Agent.ensure_started(id)

    # RESUME-9: both calls are put to the user again, in the state they were in,
    # and no model call and no tool runs before they decide.
    assert_receive {:agent, ^id, {:status, :awaiting_approval}}, 10_000

    snapshot = Agent.snapshot(id)
    assert snapshot.status == :awaiting_approval
    assert snapshot.tool_status["c1"] == :awaiting_approval
    assert snapshot.tool_status["c2"] == :awaiting_approval
    assert FakeLLM.requests() == []

    # Nothing says the app restarted: the turn is waiting, not interrupted
    # (RESUME-9), and its record still says a step waits for the user.
    refute Enum.any?(snapshot.messages, &Map.get(&1.meta, :interrupted))
    assert Store.load_turn(id) == turn

    # RESUME-11: what the user decides is the turn's own work — the two calls run
    # where the restart cut them off, in their own order, and the turn goes on in
    # the same step sequence, over the history the chat holds, with no new user
    # message and no notice.
    FakeLLM.push(FakeLLM.assistant([Message.text("Both done.")]))
    :ok = Agent.approve(id, "c1")
    :ok = Agent.approve(id, "c2")

    await_status(id, :idle)

    messages = Agent.snapshot(id).messages
    results = Enum.find(messages, &(&1.role == :tool))
    assert [%{tool_call_id: "c1"}, %{tool_call_id: "c2"}] = results.content
    assert Message.text_content(List.last(messages)) == "Both done."
    assert Enum.count(messages, &(&1.role == :user)) == 1

    # The turn is over, so its record goes with it (INTR-1).
    assert Store.load_turn(id) == nil
  end

  # RESUME-9, RESUME-11, ASK-3
  test "a turn whose step was waiting for an answer comes back waiting" do
    resume_on()

    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)

    call =
      FakeLLM.tool_call("q1", "ask_user", %{
        "question" => "Which way?",
        "options" => ["One", "Two"]
      })

    turn = %{id: "turn-1", started_at: DateTime.utc_now(), awaiting: true}
    :ok = saved_turn(id, [Message.user("ask me"), FakeLLM.assistant([call])], turn: turn)

    Agent.subscribe(id)
    {:ok, _pid} = Agent.ensure_started(id)

    # RESUME-9: the question is put to the user again and nothing runs before
    # they answer.
    assert_receive {:agent, ^id, {:status, :awaiting_input}}, 10_000
    assert Agent.snapshot(id).tool_status["q1"] == :awaiting_input
    assert FakeLLM.requests() == []

    # ASK-4, RESUME-11: the answer releases the turn and reaches the tool as an
    # ordinary answer does — the result is the one the call the restart cut off
    # would have had.
    FakeLLM.push(FakeLLM.assistant([Message.text("Thanks.")]))
    :ok = Agent.answer(id, "q1", "One")

    await_status(id, :idle)

    messages = Agent.snapshot(id).messages
    results = Enum.find(messages, &(&1.role == :tool))
    assert [%{tool_call_id: "q1", content: content}] = results.content
    assert content =~ "One"
    assert Message.text_content(List.last(messages)) == "Thanks."
  end

  # RESUME-9, RESUME-11
  test "a turn an automatic resume started, caught waiting, comes back waiting" do
    resume_on()

    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)

    calls = [FakeLLM.tool_call("c1", "shell", %{"command" => "echo one"})]

    # RESUME-5's one-resume rule is about a turn an automatic resume started, so
    # a record that says both comes back waiting: the user's decision is not one
    # the notice telling them to carry on can stand in for (RESUME-9).
    turn = %{id: "turn-1", started_at: DateTime.utc_now(), resumed: true, awaiting: true}

    :ok = saved_turn(id, [Message.user("run it"), FakeLLM.assistant(calls)], turn: turn)

    Agent.subscribe(id)
    {:ok, _pid} = Agent.ensure_started(id)

    assert_receive {:agent, ^id, {:status, :awaiting_approval}}, 10_000
    assert Agent.snapshot(id).tool_status["c1"] == :awaiting_approval
    refute Enum.any?(Agent.snapshot(id).messages, &Map.get(&1.meta, :interrupted))
    assert FakeLLM.requests() == []
  end

  # STORE-30, RESUME-9
  test "the chat's record says a step waits for the user, and stops saying so when they decide" do
    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)

    FakeLLM.push(FakeLLM.assistant([FakeLLM.tool_call("c1", "shell", %{"command" => "echo hi"})]))

    Agent.subscribe(id)
    {:ok, _pid} = Agent.ensure_started(id)

    # APPR-14, APPR-8: a new chat auto-approves what can be auto-approved, so
    # this one call is put to the user.
    :ok = Agent.set_auto_approve(id, "shell", false)
    :ok = Agent.send_message(id, "run it")

    await_status(id, :awaiting_approval)

    # RESUME-9: while the step waits for the user the record says so, which is
    # what a session starting after a restart reads it by. The turn is in flight,
    # so the record is there (STORE-30).
    assert %{id: turn_id, started_at: %DateTime{}} = waiting = Store.load_turn(id)
    assert Map.get(waiting, :awaiting) == true
    assert String.starts_with?(turn_id, id)

    # The loop's next step waits on the model, so the record can be read with the
    # user's decision made and the turn still running.
    test = self()

    FakeLLM.push(fn _request, _on_event ->
      send(test, {:model_called, self()})

      receive do
        :release ->
          {:ok,
           %{
             message: FakeLLM.assistant([Message.text("Done.")]),
             stop_reason: :end_turn,
             model: "fake",
             usage: %{}
           }}
      end
    end)

    :ok = Agent.approve(id, "c1")

    # STORE-30: the wait is cleared when the last of the calls is decided — the
    # call is running now, so a restart here closes it as SESS-21 closes one the
    # app stopped in the middle of, rather than putting it to the user again.
    assert_receive {:model_called, loop}, 20_000
    refute Map.has_key?(Store.load_turn(id), :awaiting)

    send(loop, :release)
    await_status(id, :idle)

    # INTR-1: only the turn's end takes the record off the file.
    assert Store.load_turn(id) == nil
  end

  # RESUME-10, RESUME-11
  test "continuing a turn that came back paused carries it on from the history" do
    resume_on()

    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)

    pause = %{
      Message.harness("Step limit reached (2 steps).")
      | meta: %{harness: true, limit: {:steps, 2}}
    }

    :ok =
      saved_turn(id, [Message.user("run it"), pause],
        turn: %{id: "turn-1", started_at: DateTime.utc_now()}
      )

    Agent.subscribe(id)
    {:ok, _pid} = Agent.ensure_started(id)
    assert_receive {:agent, ^id, {:status, :paused}}, 10_000

    # SESS-27: the composer is closed while the pause stands, exactly as it is
    # for a pause that was never interrupted.
    assert {:error, :busy} = Agent.send_message(id, "carry on")

    # RESUME-10: Continue is one of the same two answers, and it carries the turn
    # on from the history the chat holds.
    FakeLLM.push(FakeLLM.assistant([Message.text("Carried on.")]))
    :ok = Agent.resume(id)

    await_status(id, :idle)
    assert Agent.snapshot(id).pause == nil
    refute id in Agent.paused()

    # RESUME-10, RESUME-3: the turn carries on over the history the chat holds —
    # the message that started it and the pause's own, which a turn the app
    # restarted into is sent as INTR-3's notice is (STOP-3) — and with no new
    # user message.
    assert [request] = FakeLLM.requests()
    texts = Enum.map(request.messages, &Message.text_content/1)
    assert "run it" in texts
    assert Enum.any?(texts, &(&1 =~ "Step limit reached (2 steps)."))

    # RESUME-11: it is an ordinary turn from there — its end takes the record off
    # the chat (INTR-1), and the history holds the two messages the turn had and
    # the one it answered with, and no new user message.
    assert Store.load_turn(id) == nil

    assert [%Message{role: :user}, %Message{meta: %{limit: {:steps, 2}}}, last] =
             Agent.snapshot(id).messages

    assert Message.text_content(last) == "Carried on."
  end

  # RESUME-10, SESS-11, STOP-1
  test "failing a turn that came back paused ends it with the limit's error" do
    resume_on()

    id = Agent.new_id()
    on_exit(fn -> stop_session(id) end)

    pause = %{
      Message.harness("Standing still: shell returned the same result 4 times.")
      | meta: %{harness: true, limit: {:repetition, "shell", 4}}
    }

    :ok =
      saved_turn(id, [Message.user("run it"), pause],
        turn: %{id: "turn-1", started_at: DateTime.utc_now()}
      )

    Agent.subscribe(id)
    {:ok, _pid} = Agent.ensure_started(id)
    assert_receive {:agent, ^id, {:status, :paused}}, 10_000

    # RESUME-10: Fail ends the turn with the limit's error, as it does for a
    # pause that was never interrupted (STOP-1, LIMIT-13).
    :ok = Agent.fail_task(id)

    assert_receive {:agent, ^id, {:error, stopped}}, 10_000
    assert stopped =~ "Stopped standing still: shell returned the same result 4 times"
    await_status(id, :idle)

    assert Agent.snapshot(id).pause == nil
    assert Store.load_turn(id) == nil

    # STOP-1, STOP-2: the transcript holds both — that the turn waited and that
    # it was ended at the limit.
    messages = Agent.snapshot(id).messages
    assert %Message{meta: %{limit: {:repetition, "shell", 4}}} = Enum.at(messages, -2)
    assert %Message{meta: %{stopped: :limit}} = List.last(messages)

    # RESUME-10: and its next message starts a new turn, as it does after a pause
    # that was never interrupted.
    FakeLLM.push(FakeLLM.assistant([Message.text("Fresh turn.")]))
    :ok = Agent.send_message(id, "again")
    await_status(id, :idle)
    assert Message.text_content(List.last(Agent.snapshot(id).messages)) == "Fresh turn."
  end

  # RESUME-7, SUBTASK-20, SUBTASK-27, SUBTASK-33
  test "a resumed sub-task chat is still its parent's child, and its result reaches it" do
    resume_on()

    parent = Agent.new_id()
    child = Agent.new_id()
    on_exit(fn -> stop_session(child) end)

    # STORE-16: the metadata a child is a child by is its parent and when it
    # started. The keys an earlier version also wrote — a title, a brief, the
    # call that started it, the commit it began from — are read past: the chat is
    # resumed either way (RESUME-7).
    task = %{
      parent_id: parent,
      parent_call_id: "call-1",
      title: "T",
      brief: "B",
      start_commit: "0000000000000000000000000000000000000000"
    }

    :ok = saved_turn(child, [Message.user("do it")], task: task)

    # The child's resumed turn: a command the user approves, then its last act,
    # marking its chat done (SUBTASK-33).
    FakeLLM.push(FakeLLM.assistant([FakeLLM.tool_call("c1", "shell", %{"command" => "echo hi"})]))

    FakeLLM.push(
      FakeLLM.assistant([Message.text("did it"), FakeLLM.tool_call("d1", "mark_done", %{})])
    )

    Agent.subscribe(child)
    {:ok, _pid} = Agent.ensure_started(child)

    assert_receive {:agent, ^child, {:message, %Message{meta: %{interrupted: true}}}}
    await_status(child, :awaiting_approval)

    # RESUME-7: nothing had to be taken again — the child is resumed like any
    # chat because its saved chat says it is one — and its own chat's status is
    # `working` rather than `interrupted` (UI-72, STORE-31).
    assert Store.load_task(child).parent_id == parent
    assert %{interrupted: false} = listed(child)
    refute Map.has_key?(listed(child), :task_status)
    assert EliaWeb.ChatStatus.for_chat(listed(child), %{running: [child]}) == "working"

    # SUBTASK-33, SUBTASK-13: marking the chat done ends the task, and the result
    # is saved with it by the child's own session.
    :ok = Agent.approve(child, "c1")

    assert %{"task_id" => ^child, "summary" => "did it"} = await_task_result(child)

    # SUBTASK-27: so the parent's wait gets the result at once, rather than being
    # left waiting for a chat that ended long ago — and the result is the two
    # keys it is (SUBTASK-9).
    assert {:ok, json} = Tasks.await_task(%{"task_id" => child}, %{session_id: parent})

    assert %{"task_id" => ^child, "summary" => "did it"} = decoded = Jason.decode!(json)
    assert Map.keys(decoded) |> Enum.sort() == ["summary", "task_id"]
    assert %{result: %{"summary" => "did it"}} = Store.load_task(child)
  end

  # RESUME-7: a child whose chat says it is one is resumed, and nothing is taken
  # again — there is no writer lock and no registry of running children to hold
  # one (the retired SUBTASK-4, SUBTASK-11), so two children of the same tree
  # simply run (SUBTASK-23).
  test "two resumed children of the same workspace are both resumed" do
    resume_on()

    parent = Agent.new_id()
    first = Agent.new_id()
    second = Agent.new_id()
    on_exit(fn -> Enum.each([first, second], &stop_session/1) end)

    :ok = saved_turn(first, [Message.user("do it")], task: %{parent_id: parent})
    :ok = saved_turn(second, [Message.user("do it")], task: %{parent_id: parent})

    FakeLLM.push(FakeLLM.assistant([Message.text("Carried on.")]))
    FakeLLM.push(FakeLLM.assistant([Message.text("Carried on.")]))

    refute Agent.live?(first)
    refute Agent.live?(second)

    assert :ok = Elia.Agent.Resumer.resume_interrupted()

    assert Agent.live?(first)
    assert Agent.live?(second)

    # Both carry their turns on, one model call each.
    for id <- [first, second], do: await_idle(id)
  end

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
end
