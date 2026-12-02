defmodule Elia.EliaApiTest do
  # EAPI-1 to EAPI-14 and EAPI-17 to EAPI-21 (specs/elia-api.md): the one route
  # another program on this machine calls, the operator's toolset behind it, and
  # the bound on what a caller is answered with. The whole file drives sessions
  # and starts chats, so it is not async.
  use EliaWeb.ConnCase, async: false

  alias Elia.Api.{Config, Operator, Tools}
  alias Elia.{Agent, FakeLLM, OperatorLog, Projects, Settings, Skills, Store}
  alias Elia.LLM.Message

  @moduletag timeout: 120_000

  setup do
    start_supervised!(FakeLLM)
    OperatorLog.clear()

    # Every test makes its own operator chat and its own token, and cleans up
    # after itself: the chats saved while it ran, and the sessions of them.
    before = MapSet.new(for entry <- Store.list(1000), do: entry.id)
    Settings.delete(:elia_api)

    on_exit(fn ->
      Settings.delete(:elia_api)
      OperatorLog.clear()

      for entry <- Store.list(1000), not MapSet.member?(before, entry.id) do
        stop_session(entry.id)
        Store.delete(entry.id)
      end
    end)

    :ok
  end

  ## Helpers

  defp token, do: Config.token()

  defp operator, do: Config.operator_chat_id()

  defp request(conn, text, opts \\ []) do
    conn
    |> put_req_header("content-type", "text/plain")
    |> put_req_header("x-elia-token", Keyword.get(opts, :token, token()))
    |> post("/api/elia", text)
  end

  # SUITE-9: a scripted turn. A pushed turn is the message the provider answers
  # with; a function turn returns the provider's own result, which is what a
  # turn that calls a tool needs.
  defp reply(text), do: FakeLLM.assistant([Message.text(text)])

  defp answered(blocks, stop_reason) do
    {:ok,
     %{
       message: FakeLLM.assistant(blocks),
       stop_reason: stop_reason,
       model: "fake",
       usage: %{}
     }}
  end

  defp new_session(opts \\ []) do
    id = Agent.new_id()

    {:ok, _pid} =
      Agent.ensure_started(
        id,
        Keyword.merge([loop_opts: [llm: %{provider: FakeLLM}], auto_approve: []], opts)
      )

    Agent.subscribe(id)
    id
  end

  defp stop_session(id) do
    for {pid, _} <- Registry.lookup(Elia.Agent.Registry, id),
        do: DynamicSupervisor.terminate_child(Elia.Agent.Supervisor, pid)

    :ok
  end

  # The chats this test's own run made, other than the operator's.
  defp made_chats(pre) do
    for entry <- Store.list(1000),
        not MapSet.member?(pre, entry.id),
        entry.id != operator(),
        do: entry.id
  end

  defp snapshot_ids, do: MapSet.new(for entry <- Store.list(1000), do: entry.id)

  # EAPI-9, EAPI-10: what the operator reads of one chat, decoded.
  defp state(chat_id) do
    assert {:ok, body} = Tools.chat_state(%{"chat_id" => chat_id}, %{})
    Jason.decode!(body)
  end

  # Whether the request already carries a tool's result, which is what tells the
  # step after a tool call from the one before it.
  defp answered?(request) do
    Enum.any?(request.messages || [], fn message ->
      Enum.any?(message.content, &(&1.type == :tool_result))
    end)
  end

  defp await_status(id, status) do
    Agent.subscribe(id)

    receive do
      {:agent, ^id, {:status, ^status}} -> :ok
    after
      10_000 -> flunk("chat #{id} never reached #{status}")
    end
  end

  # Waits out a session's going: the registry drops a chat's entry when it
  # handles the process's exit, so `Agent.live?/1` can still answer true just
  # after the session was stopped.
  defp await_no_session(id, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 5_000

    cond do
      not Agent.live?(id) ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("chat #{id} still has a session")

      true ->
        Process.sleep(20)
        await_no_session(id, deadline)
    end
  end

  # Waits for a chat's turn to have ended by looking at it rather than by an
  # event: a turn that ends before the wait begins announces its end to nobody
  # listening.
  defp await_idle(id, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 15_000

    cond do
      Agent.live?(id) and Agent.snapshot(id).status == :idle ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("chat #{id} never reached idle")

      true ->
        Process.sleep(50)
        await_idle(id, deadline)
    end
  end

  ## EAPI-1

  # EAPI-1: the request's body is the caller's text and the response's body is
  # the operator's reply text.
  test "the route takes text and answers the operator's reply as text", %{conn: conn} do
    FakeLLM.push(reply("Right away."))

    conn = request(conn, "start a chat about the release notes")

    assert conn.status == 200
    assert conn.resp_body == "Right away."
    assert get_resp_header(conn, "content-type") == ["text/plain; charset=utf-8"]

    assert [_sent] = FakeLLM.requests()
  end

  # EAPI-1: the reply is the operator's own words and never the caller's back —
  # the operator's chat holds the request's message too, so it is the operator's
  # last message that is answered with. A turn that ended without words says so
  # rather than answering with something that is not the operator's.
  test "the reply is the operator's last message, not the caller's", %{conn: conn} do
    FakeLLM.push(reply("The chat is under way."))

    answered = request(conn, "is the chat under way?")

    assert answered.resp_body == "The chat is under way."
    refute answered.resp_body =~ "is the chat under way?"

    # ...and a turn that ended with nothing to say.
    FakeLLM.push(FakeLLM.assistant([]))

    silent = request(conn, "say nothing")

    assert silent.status == 200
    assert silent.resp_body == "The operator finished its turn without a reply."
    refute silent.resp_body =~ "say nothing"
  end

  ## EAPI-2

  # EAPI-2: a request without the token, or with one that isn't it, is refused
  # with 401 and nothing runs.
  test "a request without the token, or with the wrong one, is refused", %{conn: conn} do
    FakeLLM.push(reply("Right away."))

    refused = request(conn, "hello", token: "")
    assert refused.status == 401
    assert refused.resp_body =~ "x-elia-token"

    # The header is not there at all.
    without = conn |> put_req_header("content-type", "text/plain") |> post("/api/elia", "hello")
    assert without.status == 401

    wrong = request(conn, "hello", token: token() <> "x")
    assert wrong.status == 401

    # Nothing ran: no model call, and the operator has no such message.
    assert FakeLLM.requests() == []

    # ...and with the token it is answered (EAPI-1).
    assert request(conn, "hello").status == 200
    assert [_one] = FakeLLM.requests()
  end

  # EAPI-2: a token saved blank refuses every caller rather than letting every
  # one through.
  test "a blank token refuses every caller", %{conn: conn} do
    :ok = Config.put("", 100)

    assert request(conn, "hello", token: "").status == 401
    assert request(conn, "hello", token: "anything").status == 401
    assert FakeLLM.requests() == []
  end

  ## EAPI-3

  # EAPI-3: an empty body, and one longer than the configured limit, is refused
  # with 422 and nothing runs.
  test "an empty body and one over the limit are refused with 422", %{conn: conn} do
    :ok = Config.put(token(), 5)
    FakeLLM.push(reply("Answered."))

    empty = request(conn, "")
    assert empty.status == 422
    assert empty.resp_body =~ "empty"

    blank = request(conn, "   ")
    assert blank.status == 422

    over = request(conn, "123456")
    assert over.status == 422
    assert over.resp_body =~ "longer than 5 bytes"

    # At the limit it is answered.
    assert request(conn, "12345").status == 200
    assert [_one] = FakeLLM.requests()
  end

  ## EAPI-4

  # EAPI-4: a request is a user message in one long-lived operator session, and a
  # later request continues that same session.
  test "a later request continues the same operator session", %{conn: conn} do
    FakeLLM.push(reply("I will."))
    assert request(conn, "the first thing").status == 200

    FakeLLM.push(reply("Still here."))
    assert request(conn, "the second thing").status == 200

    # The second request carries what the caller said before and what the
    # operator answered, so it is the same conversation.
    assert [_first, second] = FakeLLM.requests()

    said = Enum.map(second.messages, &{&1.role, Message.text_content(&1)})
    assert {:user, "the first thing"} in said
    assert {:assistant, "I will."} in said
    assert {:user, "the second thing"} in said

    # One operator chat, saved, and the same one both times.
    assert Store.exists?(operator())
  end

  ## EAPI-6

  # EAPI-6: a request that arrives while the operator's turn is still running is
  # refused with 409 and changes nothing (SESS-3).
  test "a request while the operator is working is refused with 409", %{conn: conn} do
    id = operator()

    FakeLLM.push(fn _request, _on_event ->
      Process.sleep(700)
      answered([Message.text("Late.")], :end_turn)
    end)

    first = Task.async(fn -> request(conn, "the long one") end)

    await_status(id, :running)

    busy = request(conn, "the second one")
    assert busy.status == 409
    assert busy.resp_body =~ "still working"

    # The refused request changed nothing: one model call, and one user message.
    assert Task.await(first, 30_000).resp_body == "Late."
    assert [_one] = FakeLLM.requests()

    said = for message <- Agent.snapshot(id).messages, do: Message.text_content(message)
    assert "the long one" in said
    refute "the second one" in said
  end

  ## EAPI-5

  # EAPI-5: the operator's session runs the chat-management tools and no others
  # — no tool that runs a command, reads or writes a file, or opens a terminal.
  test "the operator's tools are the chat ones and nothing else" do
    tools = Tools.tools()
    names = Enum.map(tools, & &1.name)

    assert Enum.sort(names) ==
             ~w(answer_call chat_state list_project_chats list_projects mark_chat_done
                send_to_chat start_chat stop_chat)

    # None of them is a built-in tool: the operator manages chats, and the work
    # happens in the chats it starts.
    builtin = for skill <- Skills.current(), tool <- skill.tools, do: tool.name
    assert MapSet.disjoint?(MapSet.new(names), MapSet.new(builtin))

    # SKILL-14: an explicit list of skills is the session's skills as it is, so
    # the session cannot pick up the project's own skills beside it.
    skill = Elia.Skill.from_module(Tools)
    assert Skills.resolve([skill], Projects.harness()) == [skill]

    # What a request reaches is exactly this list.
    assert Enum.map(skill.tools, & &1.name) == names

    # LOOP-8: a tool's input is checked before it runs, so a call missing what
    # the tool needs is refused in words rather than running on nothing.
    for tool <- tools do
      case tool.input_schema["required"] do
        [] ->
          :ok

        [key | _] ->
          assert {:error, message} = Elia.Tool.validate(tool, %{})
          assert message =~ key
      end
    end
  end

  ## EAPI-7

  # EAPI-7: a tool the operator calls does not pause for an approval — the ones
  # that could ask are auto-approved for the operator's chat before the request
  # runs (APPR-8) — so a turn ends in a reply rather than in a wait.
  test "a request whose turn calls a tool that needs approval is still answered", %{conn: conn} do
    id = operator()

    # A chat of the project, for the operator's call to act on.
    watched = Agent.new_id()
    :ok = Store.save(watched, [Message.user("a chat of the harness")], project: "harness")

    # `mark_chat_done` is a tool that needs approval (EAPI-5), so a turn calling
    # it would wait for one if the operator's chat had not auto-approved it.
    scripted = fn request, _on_event ->
      if Enum.any?(request.tools || [], &(&1.name == "mark_chat_done")) and
           not answered?(request) do
        answered(
          [FakeLLM.tool_call("c1", "mark_chat_done", %{"chat_id" => watched, "done" => true})],
          :tool_use
        )
      else
        answered([Message.text("Marked it done.")], :end_turn)
      end
    end

    FakeLLM.push(scripted)
    FakeLLM.push(scripted)

    conn = request(conn, "that chat is finished")

    assert conn.status == 200
    assert conn.resp_body == "Marked it done."

    snapshot = Agent.snapshot(id)

    # The turn never waited on a call of its own, and it ended.
    assert snapshot.status == :idle
    refute snapshot.status in [:awaiting_approval, :awaiting_input]

    # APPR-8: the operator's chat auto-approves every tool that could ask, so the
    # call ran rather than waiting — and it did its work.
    assert "mark_chat_done" in snapshot.settings.auto_approve
    assert Store.load_done(watched)

    # A tool that can never be approved needs none (APPR-13): asking to
    # auto-approve one is answered for, not a failure that stops the rest.
    assert {:error, _reason} = Agent.set_auto_approve(id, "list_projects", true)
    assert Agent.snapshot(id).status == :idle
  end

  ## EAPI-8, EAPI-14

  # EAPI-4, EAPI-5: the operator chat runs the operator's tools whichever way its
  # session was started — here plainly, as the chat page starts it when the user
  # opens the chat the settings page links to, with no options and no chat saved
  # yet.
  test "the operator's chat runs the operator's tools however its session was started" do
    id = operator()

    refute Store.exists?(id)
    {:ok, _pid} = Agent.ensure_started(id)

    FakeLLM.push(FakeLLM.assistant([Message.text("Ready.")]))
    :ok = Agent.send_message(id, "hello")
    await_idle(id)

    # The request carried the chat tools and nothing else — no `shell`, no
    # `read_file`, no `terminal`, no `spawn_task`.
    assert [%{tools: tools}] = FakeLLM.requests()
    names = Enum.sort(Enum.map(tools, & &1.name))
    assert names == Enum.sort(Enum.map(Tools.tools(), & &1.name))
    refute "shell" in names
    refute "terminal_start" in names

    # ...and an ordinary chat of the user's, started the same way, carries the
    # ordinary tools: the check is the chat, not the session.
    other = Agent.new_id()
    :ok = Store.save(other, [], project: "harness")
    {:ok, _pid} = Agent.ensure_started(other)
    FakeLLM.push(FakeLLM.assistant([Message.text("Ready.")]))
    :ok = Agent.send_message(other, "hello")
    await_idle(other)

    assert [_first, %{tools: theirs}] = FakeLLM.requests()
    their_names = Enum.map(theirs, & &1.name)
    assert "shell" in their_names
    refute "start_chat" in their_names
  end

  # EAPI-8, EAPI-14: a tool makes a chat in a named project with an initial task
  # and answers its id; the chat belongs to that project and carries the marker
  # of EAPI-14.
  test "start_chat makes a chat in the named project, with the task as its message" do
    before = snapshot_ids()
    FakeLLM.push(FakeLLM.assistant([Message.text("On it.")]))

    assert {:ok, body} =
             Tools.start_chat(%{"project" => "harness", "task" => "write the release notes"}, %{})

    %{"chat_id" => id, "project" => name} = Jason.decode!(body)
    assert name == Projects.harness().name

    assert Store.exists?(id)
    assert Store.load_project(id) == Projects.harness().id
    assert Store.load_project(id) == "harness"

    # EAPI-8, PROJ-9: the chat works in its project's folder, as any chat of
    # that project does.
    await_idle(id)
    assert Agent.cwd(id) == Projects.harness().folder

    # EAPI-14, STORE-56: the marker, in a saved field of the chat's own — and no
    # task metadata at all, so it is not a sub-task of anything (STORE-16).
    assert Store.load_api_marker(id) == Elia.Api.marker()
    refute Map.has_key?(Store.load_meta(id), :task)
    assert Store.load_task(id) == nil

    # The task is the chat's own first message, and its turn answered it.
    await_idle(id)

    assert [message | rest] = Agent.snapshot(id).messages
    assert Message.text_content(message) == "write the release notes"
    assert [answered | _] = rest
    assert Message.text_content(answered) == "On it."

    # EAPI-5, EAPI-8: the chat the operator started is an ordinary chat of its
    # project — its turn ran with that project's tools, not the operator's, so
    # the work happens there and not here.
    assert [%{tools: tools}] = FakeLLM.requests()
    names = Enum.map(tools, & &1.name)
    assert "shell" in names
    refute "start_chat" in names

    assert [id] == made_chats(before)
  end

  # EAPI-8: a project that is not there is refused, and no chat is made.
  test "start_chat refuses a project that isn't there, and a blank task" do
    before = snapshot_ids()

    assert {:error, message} = Tools.start_chat(%{"project" => "no such", "task" => "x"}, %{})
    assert message =~ "no project called"
    assert message =~ Projects.harness().name

    assert {:error, message} = Tools.start_chat(%{"project" => "harness", "task" => "  "}, %{})
    assert message =~ "task must not be blank"

    assert made_chats(before) == []
  end

  # EAPI-8: the operator reaches the project by id and by folder as well, which
  # is what `list_projects` hands it.
  test "a project is found by its name, its id or its folder" do
    assert {:ok, body} = Tools.list_projects(%{}, %{})
    %{"projects" => [project | _]} = Jason.decode!(body)
    assert project["name"] == Projects.harness().name
    assert project["id"] == "harness"
    assert project["default"] == true

    for name <- [project["name"], project["id"], project["folder"]] do
      assert {:ok, _body} = Tools.list_projects(%{}, %{})
      assert {:ok, body} = Tools.start_chat(%{"project" => name, "task" => "look it up"}, %{})
      %{"chat_id" => id} = Jason.decode!(body)
      assert Store.load_project(id) == "harness"
    end
  end

  ## EAPI-9, EAPI-10

  # EAPI-9, EAPI-10: a chat's state is its status, its title, its last message
  # and its open calls — each of the latter with its call id and whether it
  # awaits an approval or an answer (SESS-34).
  test "a chat's state is read from its session, and a chat that isn't running is read from the store" do
    saved = Agent.new_id()
    :ok = Store.save(saved, [Message.user("the title of it")], project: "harness")

    assert %{
             "status" => "idle",
             "done" => false,
             "title" => "the title of it",
             "last_message" => "the title of it",
             "open_calls" => []
           } = state(saved)

    # EAPI-9: reading a chat starts no session for it.
    refute Agent.live?(saved)

    # A live one, waiting on an approval.
    live = new_session()
    FakeLLM.push(FakeLLM.assistant([FakeLLM.tool_call("c1", "shell", %{"command" => "echo hi"})]))
    :ok = Agent.send_message(live, "run it")
    await_status(live, :awaiting_approval)

    assert %{
             "status" => "awaiting_approval",
             "last_message" => "run it",
             "open_calls" => [%{"call_id" => "c1", "awaits" => "approval"}]
           } = state(live)

    # And one waiting on an answer.
    asking = new_session()

    FakeLLM.push(
      FakeLLM.assistant([
        FakeLLM.tool_call("c2", "ask_user", %{"question" => "Which way?", "options" => ["a", "b"]})
      ])
    )

    :ok = Agent.send_message(asking, "ask me")
    await_status(asking, :awaiting_input)

    assert %{
             "status" => "awaiting_input",
             "open_calls" => [%{"call_id" => "c2", "awaits" => "answer"}]
           } = state(asking)

    # A chat the store does not hold is refused, not invented.
    assert {:error, message} = Tools.chat_state(%{"chat_id" => Agent.new_id()}, %{})
    assert message =~ "no chat"
    assert {:error, _message} = Tools.chat_state(%{"chat_id" => "not an id!"}, %{})
  end

  # EAPI-9: a tool lists the chats of a project.
  test "list_project_chats lists a project's chats, newest first" do
    mine = Agent.new_id()
    :ok = Store.save(mine, [Message.user("mine")], project: "harness")

    assert {:ok, body} = Tools.list_project_chats(%{"project" => "harness"}, %{})
    %{"project" => name, "chats" => chats} = Jason.decode!(body)
    assert name == Projects.harness().name

    assert %{"chat_id" => ^mine, "title" => "mine", "done" => false} =
             Enum.find(chats, &(&1["chat_id"] == mine))

    assert {:error, message} = Tools.list_project_chats(%{"project" => "nope"}, %{})
    assert message =~ "no project called"
  end

  ## EAPI-11

  # EAPI-11: an open call is answered by its id — an approval approved or denied,
  # a call that awaits input given an answer — and a call id that is not open in
  # that chat is refused, changing nothing.
  test "an open call is decided by its id" do
    id = new_session()
    FakeLLM.push(FakeLLM.assistant([FakeLLM.tool_call("c1", "shell", %{"command" => "echo hi"})]))
    FakeLLM.push(reply("Ran it."))
    :ok = Agent.send_message(id, "run it")
    await_status(id, :awaiting_approval)

    # A call id that is not open: nothing changes.
    assert {:error, message} =
             Tools.answer_call(%{"chat_id" => id, "call_id" => "nope", "approve" => true}, %{})

    assert message =~ "not waiting on call nope"
    assert Agent.snapshot(id).status == :awaiting_approval

    # An approval given for a call that is open: it runs, and the turn goes on.
    assert {:ok, message} =
             Tools.answer_call(%{"chat_id" => id, "call_id" => "c1", "approve" => true}, %{})

    assert message =~ "Approved call c1"
    await_idle(id)

    # Denying it is the other answer.
    denied = new_session()

    FakeLLM.push(FakeLLM.assistant([FakeLLM.tool_call("c2", "shell", %{"command" => "echo hi"})]))

    FakeLLM.push(reply("Understood."))
    :ok = Agent.send_message(denied, "run it")
    await_status(denied, :awaiting_approval)

    assert {:ok, message} =
             Tools.answer_call(%{"chat_id" => denied, "call_id" => "c2", "approve" => false}, %{})

    assert message =~ "Denied call c2"
    await_idle(denied)
  end

  # EAPI-11: a call that awaits an answer is given one (ASK).
  test "a call that awaits an answer is answered" do
    id = new_session()

    FakeLLM.push(
      FakeLLM.assistant([
        FakeLLM.tool_call("c1", "ask_user", %{"question" => "Which way?", "options" => ["a", "b"]})
      ])
    )

    FakeLLM.push(reply("Thanks."))
    :ok = Agent.send_message(id, "ask me")
    await_status(id, :awaiting_input)

    # A blank answer is refused, and nothing changes.
    assert {:error, message} =
             Tools.answer_call(%{"chat_id" => id, "call_id" => "c1", "answer" => "  "}, %{})

    assert message =~ "must not be blank"
    assert Agent.snapshot(id).status == :awaiting_input

    assert {:ok, message} =
             Tools.answer_call(
               %{"chat_id" => id, "call_id" => "c1", "answer" => "The left one."},
               %{}
             )

    assert message =~ "Answered call c1"
    await_idle(id)

    # The answer reached the tool's result.
    results =
      for message <- Agent.snapshot(id).messages,
          block <- message.content,
          block.type == :tool_result,
          do: block.content

    assert Enum.any?(results, &(&1 =~ "The left one."))
  end

  # EAPI-11: a chat with no session has nothing open, so nothing is answered.
  test "a call id in a chat that isn't running is refused" do
    saved = Agent.new_id()
    :ok = Store.save(saved, [Message.user("hi")], project: "harness")

    assert {:error, message} =
             Tools.answer_call(%{"chat_id" => saved, "call_id" => "c1", "approve" => true}, %{})

    assert message =~ "is not running"
    refute Agent.live?(saved)

    # ...and a call with neither an approval nor an answer is no call to answer.
    id = new_session()

    assert {:error, message} = Tools.answer_call(%{"chat_id" => id, "call_id" => "c1"}, %{})
    assert message =~ "Give `approve`"
  end

  ## EAPI-12

  # EAPI-12: a tool sends a follow-up message to a chat that already exists
  # (SESS-3).
  test "send_to_chat sends a chat's next message" do
    id = Agent.new_id()
    :ok = Store.save(id, [Message.user("the first thing")], project: "harness")

    FakeLLM.push(reply("On it."))

    assert {:ok, message} =
             Tools.send_to_chat(%{"chat_id" => id, "text" => "the next thing"}, %{})

    assert message =~ "Sent to chat #{id}"
    await_idle(id)

    said = for message <- Agent.snapshot(id).messages, do: Message.text_content(message)
    assert "the next thing" in said

    # A chat that isn't there is refused, and so is a blank message.
    missing = Agent.new_id()
    assert {:error, message} = Tools.send_to_chat(%{"chat_id" => missing, "text" => "hi"}, %{})
    assert message =~ "no chat"
    assert {:error, message} = Tools.send_to_chat(%{"chat_id" => id, "text" => " "}, %{})
    assert message =~ "text must not be blank"
    refute Store.exists?(missing)
  end

  # EAPI-12: a chat still working on its last message refuses the follow-up
  # (SESS-3).
  test "send_to_chat refuses a chat that is still working" do
    id = new_session()

    FakeLLM.push(fn _request, _on_event ->
      Process.sleep(700)
      answered([Message.text("Late.")], :end_turn)
    end)

    :ok = Agent.send_message(id, "the long one")
    await_status(id, :running)

    assert {:error, message} =
             Tools.send_to_chat(%{"chat_id" => id, "text" => "a follow-up"}, %{})

    assert message =~ "still working"

    await_idle(id)
  end

  ## EAPI-13

  # EAPI-13: a tool stops a chat's running turn (SESS-8), and a tool marks a chat
  # done (DONE-1).
  test "stop_chat stops the turn, and mark_chat_done marks the chat done" do
    id = new_session()

    FakeLLM.push(fn _request, _on_event ->
      Process.sleep(2_000)
      answered([Message.text("Late.")], :end_turn)
    end)

    :ok = Agent.send_message(id, "the long one")
    await_status(id, :running)

    assert {:ok, message} = Tools.stop_chat(%{"chat_id" => id}, %{})
    assert message =~ "Stopped what chat #{id} was doing"
    await_idle(id)

    # Stopping a chat with nothing running is answered for, not refused.
    assert {:ok, message} = Tools.stop_chat(%{"chat_id" => id}, %{})
    assert message =~ "was not running"

    # DONE-1: marked done, and it can still be continued (DONE-9).
    assert {:ok, message} = Tools.mark_chat_done(%{"chat_id" => id, "done" => true}, %{})
    assert message =~ "marked done"
    assert Store.load_done(id)
    assert state(id)["done"] == true

    assert {:ok, message} = Tools.mark_chat_done(%{"chat_id" => id, "done" => false}, %{})
    assert message =~ "open again"
    refute Store.load_done(id)

    # A chat that isn't there is refused by both.
    missing = Agent.new_id()
    assert {:error, _message} = Tools.stop_chat(%{"chat_id" => missing}, %{})
    assert {:error, _message} = Tools.mark_chat_done(%{"chat_id" => missing}, %{})
  end

  ## EAPI-14

  # EAPI-14: a chat the operator makes is told apart from a chat the user began
  # — which is what the marker is for — and the marker is read from the chat's
  # own field and never from the task metadata a sub-task owns (STORE-16).
  test "a chat the user began and a sub-task carry no marker" do
    id = Agent.new_id()
    on_exit(fn -> Store.delete(id) end)
    :ok = Store.save(id, [], project: "harness")

    # A chat the user began: no marker, and no key of its own either — which is
    # also the shape a chat saved before this key existed has, so nothing has to
    # be migrated.
    assert Store.load_api_marker(id) == nil
    refute Elia.Api.marked?(Store.load_api_marker(id))
    refute Map.has_key?(Store.load_meta(id), :api_marker)

    # A sub-task: its metadata is a parent and no marker, and it reads exactly
    # as it did before (STORE-16, STORE-17).
    child = Agent.new_id()
    on_exit(fn -> Store.delete(child) end)

    :ok =
      Store.save(child, [],
        task: %{parent_id: id, started_at: DateTime.utc_now(), result: %{"summary" => "done"}}
      )

    assert Store.load_api_marker(child) == nil
    refute Elia.Api.marked?(Store.load_api_marker(child))
    assert %{parent_id: ^id, result: %{"summary" => "done"}} = Store.load_task(child)

    # The shape an earlier revision of this feature wrote, with the marker in
    # `task` instead of in a key of its own: it reads as a chat the user began,
    # and as no sub-task either, so nothing nests it and no result is written
    # into it (EAPI-17).
    old = Agent.new_id()
    on_exit(fn -> Store.delete(old) end)
    :ok = Store.save(old, [], task: %{origin: "elia_api"})

    refute Elia.Api.marked?(Store.load_api_marker(old))
    assert Store.load_task(old) == nil
  end

  # EAPI-14: the marker is a key of the chat's own, so it survives the session
  # that wrote it. The path that lost it while it rode in the task metadata is
  # the ordinary one: a restart, then the chat used again — a session started
  # with no `task:` option at all, whose save writes the chat's record whole.
  test "the marker survives a restart and a later use of the chat" do
    FakeLLM.push(reply("On it."))

    assert {:ok, body} =
             Tools.start_chat(%{"project" => "harness", "task" => "write the notes"}, %{})

    %{"chat_id" => id} = Jason.decode!(body)
    await_idle(id)

    assert Store.load_api_marker(id) == Elia.Api.marker()

    # The restart: the session goes, and the chat's file is all that is left.
    stop_session(id)
    await_no_session(id)
    assert Store.load_api_marker(id) == Elia.Api.marker()

    # ...and the chat is used again — the chat page's own path, a session with no
    # option, which reads the marker back and writes it with every save.
    FakeLLM.push(reply("Still here."))
    {:ok, _pid} = Agent.ensure_started(id)
    :ok = Agent.send_message(id, "where were we?")
    await_idle(id)

    assert Store.load_api_marker(id) == Elia.Api.marker()
    # EAPI-17: and it is still no sub-task of anything.
    assert Store.load_task(id) == nil
  end

  ## EAPI-17

  # EAPI-17, SUBTASK-33: a chat the operator started is an ordinary chat of the
  # user's, so marking it done writes no task result — a result belongs to a chat
  # whose metadata names the parent it reports to, and this one has no parent.
  test "marking a chat the operator started done writes no task result" do
    FakeLLM.push(reply("On it."))

    assert {:ok, body} =
             Tools.start_chat(%{"project" => "harness", "task" => "write the notes"}, %{})

    %{"chat_id" => id} = Jason.decode!(body)
    await_idle(id)

    # EAPI-14, STORE-56: the marker is a key of the chat's own and its task
    # metadata is empty — the state a task result must not be written into.
    assert Agent.snapshot(id).task == nil
    assert Store.load_api_marker(id) == Elia.Api.marker()

    assert {:ok, message} = Tools.mark_chat_done(%{"chat_id" => id}, %{})
    assert message =~ "marked done"
    assert Store.load_done(id)

    refute Map.has_key?(Store.load_meta(id), :task)
    assert Store.load_api_marker(id) == Elia.Api.marker()
    # STORE-17: still no task of anything, so nothing nests it and nothing reads
    # a result out of it.
    assert Store.load_task(id) == nil
  end

  ## EAPI-18

  # EAPI-18: the operator's own chat is no chat a tool is for — a caller that
  # named it would be asking the operator to stop its own running turn or mark
  # its own chat done — so it is refused, and nothing changes.
  test "a tool that names the operator's own chat is refused" do
    id = operator()

    calls = [
      {:send_to_chat, %{"chat_id" => id, "text" => "hello"}},
      {:stop_chat, %{"chat_id" => id}},
      {:mark_chat_done, %{"chat_id" => id, "done" => true}}
    ]

    # EAPI-4: the operator's chat is the one the settings name, and it is refused
    # with the reason — before anything is started or saved for it, so no tool
    # makes a chat and none is stopped or marked.
    for {tool, input} <- calls do
      assert {:error, message} = apply(Tools, tool, [input, %{}])
      assert message =~ "operator's own chat"
    end

    refute Agent.live?(id)
    refute Store.exists?(id)

    # ...and the same refusal for the chat as it is once a turn has run and it
    # is saved, which is the shape a tool would otherwise find: the refusal is
    # the operator's chat and not a chat that isn't there.
    :ok = Store.save(id, [Message.user("hi")], project: "harness")

    for {tool, input} <- calls do
      assert {:error, message} = apply(Tools, tool, [input, %{}])
      assert message =~ "operator's own chat"
    end

    refute Agent.live?(id)
    refute Store.load_done(id)

    # EAPI-18: the tools that only read a chat are not refused. A caller reads
    # the operator's own state, and it answers a call the operator is waiting on
    # — refusing `answer_call` would stop a caller approving the operator's own
    # `start_chat`.
    assert {:ok, body} = Tools.chat_state(%{"chat_id" => id}, %{})
    assert %{"chat_id" => ^id, "status" => "idle"} = Jason.decode!(body)

    assert {:error, message} =
             Tools.answer_call(
               %{"chat_id" => id, "call_id" => "c1", "approve" => true},
               %{}
             )

    # The refusal is about the call and not about the chat: the tool read the
    # operator's own chat rather than refusing it.
    refute message =~ "operator's own chat"
  end

  ## EAPI-19

  # EAPI-19: the operator is told to answer a request as a chat rather than by
  # working or waiting here — one `start_chat` with the request as its task, and
  # its id in the reply — and to answer a later ask by reading the chat again.
  test "the operator's instructions make a request a chat whose id the reply names" do
    instructions = Tools.instructions()

    assert instructions =~ "more than a few seconds"
    assert instructions =~ "one `start_chat` with the request as its task"
    assert instructions =~ "a request for work to be done is a chat however quick it looks"
    assert instructions =~ "Then answer with that chat's id and stop"
    assert instructions =~ "never wait for it and never do the work yourself"

    # A caller that asks again later asks how it is going: the chat is read
    # again rather than what was said before being repeated.
    assert instructions =~ "read it again with `chat_state`"
  end

  ## EAPI-20

  # EAPI-20: the reply is a few sentences — the chat's id and a line on what the
  # chat does, with the task's own words left out — and the instructions say the
  # bound of EAPI-21 cuts it, so the chat's id comes first.
  test "the operator's instructions keep a reply to a few sentences" do
    instructions = Tools.instructions()

    assert instructions =~ "Keep the reply to a few sentences"
    assert instructions =~ "the caller hears it spoken"
    assert instructions =~ "only its first three sentences or 400 characters"
    assert instructions =~ "the chat's id first and a line, and nothing more"
    assert instructions =~ "Never repeat the task you gave the chat"
    assert instructions =~ "leave out the reasons and the detail"
  end

  ## EAPI-21

  # EAPI-21: what a caller is answered with is bounded — three sentences and 400
  # characters — cut at a sentence end, or at a space where no sentence ends
  # within the bound, and marked with `…` so no word is cut in two.
  test "a long reply is cut at the bound and a short one is answered as it is" do
    short = "Started chat `c1`; it is writing the release notes."
    assert Operator.bound(short) == short

    # Three sentences, the last of them past the bound: the reply is cut at the
    # end of the third one.
    long =
      "Started chat `c1`. It is writing the release notes. " <>
        "It will take a while. Ask me again later."

    assert Operator.bound(long) ==
             "Started chat `c1`. It is writing the release notes. It will take a while.…"

    # A bold sentence keeps its closing marks rather than leaving half of them
    # behind, and the reply is cut after the third sentence.
    bold = "**Oorzaak.** Nog iets. Derde zin. Vierde zin."
    assert Operator.bound(bold) == "**Oorzaak.** Nog iets. Derde zin.…"

    # A numbered list's `1.` opens an item rather than ending a sentence, so the
    # cut does not stop at it.
    rows = "Gedaan:\n1. de spec.\n2. de code.\n3. de tests.\n4. de commit."
    assert Operator.bound(rows) == "Gedaan:\n1. de spec.\n2. de code.\n3. de tests.…"

    # An indented item's marker is no sentence end either, while a reply that
    # opens a year is a sentence rather than a list.
    indented = "Gedaan:\n  1. de spec.\n  2. de code.\n  3. de tests.\n  4. de commit."
    assert Operator.bound(indented) == "Gedaan:\n  1. de spec.\n  2. de code.\n  3. de tests.…"

    # A CRLF line ending is one grapheme, and a list it ends is no more a series
    # of sentences than one ended by a bare newline.
    crlf = "Gedaan:\r\n1. de spec.\r\n2. de code.\r\n3. de tests.\r\n4. de commit."
    assert Operator.bound(crlf) == "Gedaan:\r\n1. de spec.\r\n2. de code.\r\n3. de tests.…"

    assert Operator.bound("2024. Dat was het jaar. Het tweede. Het derde. Het vierde.") ==
             "2024. Dat was het jaar. Het tweede.…"

    # A reply with no sentence end within the bound is cut at the last space
    # before it, never in the middle of a word.
    words = Operator.bound(String.duplicate("woord ", 100))
    assert String.ends_with?(words, "woord…")
    assert String.length(words) <= 400

    # The `…` marking the cut is inside the 400 characters rather than past them.
    assert String.length(Operator.bound(String.duplicate("x", 500))) == 400
  end

  # EAPI-21: a caller is answered with the bound, and the operator's own chat
  # keeps the whole of what it wrote, which is where the rest of it is read
  # (EAPI-4).
  test "a caller is answered with the bound and the operator's chat keeps it all",
       %{conn: conn} do
    long =
      "Started chat `c1`. It is writing the release notes. It will take a while. " <>
        "Ask me again later."

    FakeLLM.push(reply(long))

    conn = request(conn, "have the release notes written")
    assert conn.status == 200
    assert conn.resp_body == Operator.bound(long)
    assert String.ends_with?(conn.resp_body, "…")

    messages = Agent.snapshot(operator()).messages

    assert Enum.any?(messages, fn message ->
             message.role == :assistant and Message.text_content(message) == long
           end)
  end

  ## The whole way through

  # EAPI-4, EAPI-7, EAPI-8: a caller's request makes the operator start a chat,
  # which is the work happening where it belongs — and the reply is text.
  test "a request can start a chat and answer with its id", %{conn: conn} do
    before = snapshot_ids()

    # Which request reaches the provider first is the harness's business — the
    # chat the tool starts runs its own turn beside it — so the same script is
    # pushed three times: it calls the tool for the operator's first request and
    # answers in words for every other turn.
    scripted = fn request, _on_event ->
      cond do
        not Enum.any?(request.tools || [], &(&1.name == "start_chat")) ->
          # The turn of the chat the operator started: it has the tools of its
          # own project, not the operator's.
          answered([Message.text("Wrote it.")], :end_turn)

        answered?(request) ->
          # The operator's turn after the call, with the chat's id in hand.
          answered(
            [Message.text("Started chat c1; it is writing the release notes.")],
            :end_turn
          )

        true ->
          answered(
            [
              FakeLLM.tool_call("c1", "start_chat", %{
                "project" => "harness",
                "task" => "write the release notes"
              })
            ],
            :tool_use
          )
      end
    end

    FakeLLM.push(scripted)
    FakeLLM.push(scripted)
    FakeLLM.push(scripted)

    conn = request(conn, "have the release notes written")

    assert conn.status == 200
    assert conn.resp_body =~ "release notes"

    assert [chat] = made_chats(before)
    assert Store.load_project(chat) == "harness"
    assert Store.load_api_marker(chat) == Elia.Api.marker()
    refute Map.has_key?(Store.load_meta(chat), :task)

    # The operator's own chat is the session behind the route (EAPI-4).
    assert Agent.snapshot(operator()).status == :idle
  end

  ## OPLOG-3, OPLOG-4

  # OPLOG-3: a request is an entry in the operator log before its turn ends, and
  # its answer is filled in when the turn does.
  test "a request and the answer its turn ended with are written into the log", %{conn: conn} do
    FakeLLM.push(reply("Right away."))

    conn = request(conn, "start a chat about the release notes")
    assert conn.status == 200

    assert [entry] = OperatorLog.list()
    assert entry.source == :api
    assert entry.text == "start a chat about the release notes"
    assert entry.status == 200
    assert entry.reply == "Right away."
  end

  # OPLOG-4: every request the route handles is an entry, a refusal included —
  # and the token a request carried is never part of one.
  test "a refused request is an entry of its own, without the token it carried", %{conn: conn} do
    wrong = request(conn, "hello", token: "not-the-token")
    assert wrong.status == 401

    empty = request(conn, "")
    assert empty.status == 422

    assert [empty_entry, token_entry] = OperatorLog.list()

    assert empty_entry.status == 422
    assert empty_entry.text == ""
    assert empty_entry.reply =~ "empty"

    assert token_entry.status == 401
    assert token_entry.reply =~ "x-elia-token"

    # OPLOG-4: neither the right token nor the wrong one is anywhere in the log,
    # in memory or in the file it is written to.
    written = File.read!(OperatorLog.path())
    refute written =~ token()
    refute written =~ "not-the-token"
    refute Enum.any?(OperatorLog.list(), &(&1.text =~ "not-the-token"))
  end
end
