defmodule EliaWeb.OperatorLiveTest do
  # OPLOG-1 to OPLOG-12 (specs/operator-log.md): the operator log's page, and the
  # text input on it that gives the operator a command.
  use EliaWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Elia.Api.Config
  alias Elia.{Agent, FakeLLM, OperatorLog, Settings, Store}
  alias Elia.LLM.Message

  @moduletag timeout: 120_000

  setup do
    start_supervised!(FakeLLM)
    OperatorLog.clear()
    Settings.delete(:elia_api)

    before = MapSet.new(for entry <- Store.list(1000), do: entry.id)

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

  defp stop_session(id) do
    for {pid, _} <- Registry.lookup(Elia.Agent.Registry, id),
        do: DynamicSupervisor.terminate_child(Elia.Agent.Supervisor, pid)

    :ok
  end

  defp operator, do: Config.operator_chat_id()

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

  # The status of a chat is only sent to the processes subscribed when it
  # happens, so a test that waits for one subscribes before it starts the work.
  defp await_status(id, status) do
    receive do
      {:agent, ^id, {:status, ^status}} -> :ok
    after
      10_000 -> flunk("chat #{id} never reached #{status}")
    end
  end

  # OPLOG-3: waits until the entry for a command with this text carries an answer.
  defp await_answer(text, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 30_000

    case Enum.find(OperatorLog.list(), &(&1.text == text)) do
      %{status: status} = entry when is_integer(status) ->
        entry

      _none ->
        if System.monotonic_time(:millisecond) > deadline do
          flunk("no answer was written for #{inspect(text)}")
        else
          Process.sleep(50)
          await_answer(text, deadline)
        end
    end
  end

  # Waits for something written asynchronously — a cast — to have happened, so
  # the page is read after the broadcast it sent.
  defp await(fun, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 10_000

    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("it never happened")

      true ->
        Process.sleep(20)
        await(fun, deadline)
    end
  end

  defp at(html, text) do
    case :binary.match(html, text) do
      {index, _length} -> index
      :nomatch -> flunk("#{inspect(text)} is not on the page")
    end
  end

  ## OPLOG-1, OPLOG-2

  test "lists the requests the route handled, newest first, with a count", %{conn: conn} do
    OperatorLog.record("the first request", :api)
    OperatorLog.record("the second request", :api)

    {:ok, view, _html} = live(conn, ~p"/operator")

    assert has_element?(view, "#operator-count", "2 entries")
    assert has_element?(view, "#operator-entries li", "the first request")
    assert has_element?(view, "#operator-entries li", "the second request")

    # OPLOG-2: an entry names when it arrived, where it came from and its answer.
    assert has_element?(view, "#operator-entries li", "UTC")
    assert has_element?(view, "#operator-entries li", "caller")

    # OPLOG-1: newest first.
    html = render(view)
    assert at(html, "the second request") < at(html, "the first request")
  end

  # OPLOG-3: a request whose turn is still running says so rather than showing no
  # answer at all.
  test "a request still running is shown as running", %{conn: conn} do
    OperatorLog.record("still going", :api)

    {:ok, view, _html} = live(conn, ~p"/operator")

    assert has_element?(view, "#operator-entries li", "still going")
    assert has_element?(view, "#operator-entries li", "running")
  end

  # OPLOG-14: an entry an app restart read back without an answer renders as a
  # running one instead of taking the page down with it.
  test "an entry read back without an answer is shown as running", %{conn: conn} do
    File.write!(
      OperatorLog.path(),
      :erlang.term_to_binary([
        %{at: DateTime.utc_now(), text: "was running at shutdown", source: :api}
      ])
    )

    :ok = Supervisor.terminate_child(Elia.Supervisor, OperatorLog)

    on_exit(fn ->
      if Process.whereis(OperatorLog) == nil,
        do: Supervisor.restart_child(Elia.Supervisor, OperatorLog)
    end)

    {:ok, _pid} = Supervisor.restart_child(Elia.Supervisor, OperatorLog)

    {:ok, view, _html} = live(conn, ~p"/operator")

    assert has_element?(view, "#operator-count", "1 entry")
    assert has_element?(view, "#operator-entries li", "was running at shutdown")
    assert has_element?(view, "#operator-entries li", "running")
  end

  ## OPLOG-5

  test "an entry written and an answer filled in reach the page without a reload", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/operator")

    id = OperatorLog.record("appears later", :api)
    assert has_element?(view, "#operator-entries li", "appears later")

    assert :ok = OperatorLog.answer(id, 200, "Answered later.")
    await(fn -> Enum.any?(OperatorLog.list(), &(&1.reply == "Answered later.")) end)
    assert has_element?(view, "#operator-entries li", "Answered later.")
  end

  ## OPLOG-9

  test "Clear empties the log, and every open page shows it", %{conn: conn} do
    OperatorLog.record("to be cleared", :api)

    {:ok, view, _html} = live(conn, ~p"/operator")
    assert has_element?(view, "#operator-entries li", "to be cleared")

    view |> element("#operator-clear") |> render_click()

    assert has_element?(view, "#operator-count", "0 entries")
    refute has_element?(view, "#operator-entries li", "to be cleared")
    assert OperatorLog.list() == []
    refute File.read!(OperatorLog.path()) =~ "to be cleared"
  end

  ## OPLOG-10, OPLOG-12

  test "the text input gives the operator a command and its answer lands in the log",
       %{conn: conn} do
    long =
      "Started chat **`c1`** in the release project, it is at work. The task is the " <>
        "release notes. It takes a while. Ask me again later."

    FakeLLM.push(reply(long))

    {:ok, view, _html} = live(conn, ~p"/operator")

    view
    |> form("#operator-form", %{"text" => "start a chat about the release notes"})
    |> render_submit()

    entry = await_answer("start a chat about the release notes")

    # EAPI-21: the page's own input answers with the bound as the route does — and
    # the operator's chat keeps the whole of what it wrote, which is where the
    # rest of it is read (EAPI-4).
    assert String.ends_with?(entry.reply, "…")
    assert entry.reply == Elia.Api.Operator.bound(long)

    assert entry.source == :page
    assert entry.status == 200

    # OPLOG-12: the page asked for no token of its own — the route's header never
    # enters this — and the command reached the one long-lived operator chat
    # (EAPI-4).
    assert [_sent] = FakeLLM.requests()
    said = for message <- Agent.snapshot(operator()).messages, do: Message.text_content(message)
    assert "start a chat about the release notes" in said
    assert long in said

    # OPLOG-10: it appears in the log as an entry like any other.
    assert has_element?(view, "#operator-entries li", "start a chat about the release notes")
    assert has_element?(view, "#operator-entries li", "Started chat")
    assert has_element?(view, "#operator-entries li", "page")
  end

  # OPLOG-10: the box's text is the server's while it is typed, so the empty text
  # a send leaves behind is a change the browser is told about (and the box is
  # emptied, rather than keeping the command that was just given).
  test "the text box is emptied after a send", %{conn: conn} do
    FakeLLM.push(reply("Done."))

    {:ok, view, _html} = live(conn, ~p"/operator")

    # A text of its own, not the placeholder's words — the box has those whether
    # it is empty or not.
    typed = "give the operator this one"

    view |> form("#operator-form", %{"text" => typed}) |> render_change()
    assert view |> element("#operator-text") |> render() =~ typed

    view |> form("#operator-form", %{"text" => typed}) |> render_submit()
    refute view |> element("#operator-text") |> render() =~ typed
  end

  # OPLOG-10: an empty text is refused with the words a request is refused with,
  # and the refusal is an entry too.
  test "an empty text is refused as a request is", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/operator")

    view |> form("#operator-form", %{"text" => "   "}) |> render_submit()

    assert has_element?(view, "#operator-notice", "empty")

    assert [entry] = OperatorLog.list()
    assert entry.source == :page
    assert entry.status == 422
    assert entry.reply =~ "empty"
    # Nothing ran: no model call was made.
    assert FakeLLM.requests() == []
  end

  ## OPLOG-11

  test "a text given while the operator is working is refused as a request is", %{conn: conn} do
    id = operator()
    Agent.subscribe(id)

    # Three seconds, so the second submit lands well inside the first turn's
    # running state however busy the machine is.
    FakeLLM.push(fn _request, _on_event ->
      Process.sleep(3_000)
      answered([Message.text("Late.")], :end_turn)
    end)

    {:ok, view, _html} = live(conn, ~p"/operator")

    view
    |> form("#operator-form", %{"text" => "the long one"})
    |> render_submit()

    await_status(id, :running)

    view
    |> form("#operator-form", %{"text" => "the second one"})
    |> render_submit()

    busy = await_answer("the second one")
    assert busy.status == 409
    assert busy.reply =~ "still working"

    # The refused command changed nothing: the first one is the only one that ran,
    # and it is answered in the log when its turn ends.
    assert await_answer("the long one").reply == "Late."
    assert [_one] = FakeLLM.requests()
  end
end
