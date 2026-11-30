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
  end

  # OPLOG-8: writing where nothing can be written costs the file and nothing
  # else — the entry is still made, and the log goes on working.
  test "a write that cannot be made is dropped rather than raised" do
    dir = Path.dirname(OperatorLog.path())
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o500)

    on_exit(fn -> File.chmod!(dir, 0o700) end)

    assert is_integer(OperatorLog.record("a request", :api))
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
