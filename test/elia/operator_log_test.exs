defmodule Elia.OperatorLogTest do
  # OPLOG-1 to OPLOG-9 (specs/operator-log.md): the operator log — an entry for a
  # request and its answer, the cap, the file it outlives a restart in, and
  # clearing it.
  use ExUnit.Case, async: false

  alias Elia.OperatorLog

  setup do
    OperatorLog.clear()
    on_exit(&OperatorLog.clear/0)
    :ok
  end

  defp stored do
    :erlang.binary_to_term(File.read!(OperatorLog.path()))
  end

  # OPLOG-7: a start that reads the file back — what a restart and a deploy do.
  defp restart_log do
    :ok = Supervisor.terminate_child(Elia.Supervisor, OperatorLog)
    {:ok, _pid} = Supervisor.restart_child(Elia.Supervisor, OperatorLog)
  end

  # OPLOG-2, OPLOG-3
  test "an entry is written for a request and its answer filled in when the turn ends" do
    OperatorLog.subscribe()

    id = OperatorLog.record("start a chat about the release notes", :api)
    assert is_integer(id)
    assert_receive {:operator_log, :changed}, 1000

    # OPLOG-2: who asked, when, and what with.
    assert [entry] = OperatorLog.list()
    assert entry.text == "start a chat about the release notes"
    assert entry.source == :api
    assert %DateTime{} = entry.at

    # OPLOG-3: the entry is there before the turn ends, and says so.
    assert entry.status == nil
    assert entry.reply == nil

    assert :ok = OperatorLog.answer(id, 200, "Right away.")
    assert_receive {:operator_log, :changed}, 1000

    assert [answered] = OperatorLog.list()
    assert answered.status == 200
    assert answered.reply == "Right away."
    assert answered.text == entry.text

    # OPLOG-4: a request refused before any turn ran is an entry too, with no
    # text, since none of its body was read.
    assert :ok = OperatorLog.refused(401, "The x-elia-token header is missing or wrong.", :api)
    assert_receive {:operator_log, :changed}, 1000

    assert [refused, _answered] = OperatorLog.list()
    assert refused.text == ""
    assert refused.status == 401
    assert refused.reply == "The x-elia-token header is missing or wrong."
  end

  # OPLOG-2, OPLOG-10
  test "an entry names the page as where a command given there came from" do
    OperatorLog.record("from the page", :page)

    assert [%{source: :page}] = OperatorLog.list()
  end

  # OPLOG-5
  test "a page is told of an entry and of its answer" do
    assert :ok = OperatorLog.subscribe()

    id = OperatorLog.record("hello", :api)
    assert_receive {:operator_log, :changed}, 1000

    OperatorLog.answer(id, 200, "hi")
    assert_receive {:operator_log, :changed}, 1000
  end

  # OPLOG-6
  test "keeps the newest entries and drops the oldest past the cap" do
    cap = OperatorLog.max_entries()

    for i <- 1..(cap + 5), do: OperatorLog.record("entry #{i}", :api)

    entries = OperatorLog.list()

    assert length(entries) == cap
    # Newest first, and the five oldest are gone.
    assert hd(entries).text == "entry #{cap + 5}"
    assert List.last(entries).text == "entry 6"
    refute Enum.any?(entries, &(&1.text == "entry 1"))

    assert length(stored()) == cap
  end

  # OPLOG-7
  test "writes each entry and its answer to the file, and reads them back" do
    OperatorLog.subscribe()

    id = OperatorLog.record("start a chat", :api)
    assert_receive {:operator_log, :changed}, 1000

    OperatorLog.answer(id, 200, "Started.")
    assert_receive {:operator_log, :changed}, 1000

    # OPLOG-7: what is on disk as it happens: no ids, newest first, and the keys
    # an entry has nothing to say about left out.
    assert [
             %{
               at: %DateTime{},
               text: "start a chat",
               source: :api,
               status: 200,
               reply: "Started."
             }
           ] =
             stored()

    # The same entries a fresh start reads back.
    assert [%{text: "start a chat", source: :api, status: 200, reply: "Started."}] =
             OperatorLog.load()
  end

  # OPLOG-7: a request whose turn still runs is on disk without an answer.
  test "a request still running is written without a status or a reply" do
    OperatorLog.subscribe()
    OperatorLog.record("still running", :page)
    assert_receive {:operator_log, :changed}, 1000

    assert [entry] = stored()
    refute Map.has_key?(entry, :status)
    refute Map.has_key?(entry, :reply)
  end

  # OPLOG-7, OPLOG-14
  test "an entry read back without an answer is a running entry again" do
    File.write!(
      OperatorLog.path(),
      :erlang.term_to_binary([
        %{at: DateTime.utc_now(), text: "was running at shutdown", source: :api},
        %{at: DateTime.utc_now(), text: "was answered", source: :api, status: 200, reply: "yes"}
      ])
    )

    restart_log()

    assert [running, answered] = OperatorLog.list()
    assert running.text == "was running at shutdown"
    assert running.status == nil
    assert running.reply == nil
    assert answered.status == 200
    assert answered.reply == "yes"

    # A new entry's id is not one a read-back entry holds: an answer can never
    # land on the wrong entry.
    held = Enum.map(OperatorLog.list(), & &1.id)
    assert OperatorLog.record("after the restart", :api) not in held
  end

  # OPLOG-8
  test "a log file that is missing, unreadable or of another shape reads as empty" do
    path = OperatorLog.path()

    File.rm(path)
    assert OperatorLog.load() == []

    File.write!(path, "this is not an Erlang term")
    assert OperatorLog.load() == []

    # A term of another shape is not a log either.
    File.write!(path, :erlang.term_to_binary([%{text: "no time, no source"}]))
    assert OperatorLog.load() == []

    File.write!(path, :erlang.term_to_binary(%{entries: []}))
    assert OperatorLog.load() == []

    # Nor is an entry whose answer is of another kind: the page would raise on
    # it, so the file reads as empty instead.
    for entry <- [
          %{
            at: DateTime.utc_now(),
            text: "a status that is not a number",
            source: :api,
            status: "200"
          },
          %{
            at: DateTime.utc_now(),
            text: "a reply that is not words",
            source: :api,
            status: 200,
            reply: 5
          },
          %{at: DateTime.utc_now(), text: "a source nothing writes", source: "somewhere"}
        ] do
      File.write!(path, :erlang.term_to_binary([entry]))
      assert OperatorLog.load() == []
    end
  end

  # OPLOG-8: a log that is not running is nothing to record into, and no read of
  # it raises — the request an entry belongs to is never failed by the log.
  test "a log that is not running is nothing to record into" do
    :ok = Supervisor.terminate_child(Elia.Supervisor, OperatorLog)

    on_exit(fn ->
      # The supervisor owns it: put it back whether or not the assertions held.
      if Process.whereis(OperatorLog) == nil,
        do: Supervisor.restart_child(Elia.Supervisor, OperatorLog)
    end)

    assert OperatorLog.record("while the log is down", :api) == nil
    assert OperatorLog.list() == []
    assert OperatorLog.clear() == :ok
  end

  # OPLOG-8: writing where nothing can be written costs the file and nothing
  # else — the entry is still made, and the log goes on working.
  test "a write that cannot be made is dropped rather than raised" do
    dir = Path.dirname(OperatorLog.path())
    File.mkdir_p!(dir)

    on_exit(fn -> File.chmod(dir, 0o700) end)

    # A directory nothing may write in. As root the mode is not enforced and the
    # write simply succeeds — the log is no worse for it either way.
    File.chmod!(dir, 0o500)
    id = OperatorLog.record("a request", :api)
    File.chmod!(dir, 0o700)

    assert is_integer(id)
    assert [%{text: "a request"}] = OperatorLog.list()
  end

  # OPLOG-9
  test "clearing empties the log in memory and on disk, and every page is told" do
    OperatorLog.subscribe()
    OperatorLog.record("to be cleared", :api)
    assert_receive {:operator_log, :changed}, 1000

    assert :ok = OperatorLog.clear()
    assert_receive {:operator_log, :changed}, 1000

    assert OperatorLog.list() == []
    assert stored() == []
  end
end
