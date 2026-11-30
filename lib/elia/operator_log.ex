defmodule Elia.OperatorLog do
  @moduledoc """
  The operator log (spec: `specs/operator-log.md`, OPLOG): what the Elia API's
  route was asked and what it answered, newest first.

  An entry is written the moment a request arrives and its answer is written over
  it when the turn ends, so a request whose turn is still running shows as one
  (OPLOG-3). Every request is an entry, a refusal included, and what a request
  carried in its `x-elia-token` header is never one (OPLOG-4). The log outlives a
  restart and a deploy: each write reaches `.elia/operator_log.term` as it
  happens, and the entries are read back when this process starts (OPLOG-7).

  Nothing here raises for the disk or for itself: a log that is missing, unreadable
  or not of the stored shape reads as empty, a write that fails is dropped, and a
  request is never failed by the log (OPLOG-8).
  """

  use GenServer

  # OPLOG-5: what a page follows.
  @topic "operator_log"
  # OPLOG-6: the most entries kept, newest first.
  @max 200
  @filename "operator_log.term"
  # OPLOG-2: where an entry came from — a caller of the route, or the page's own
  # input.
  @sources [:api, :page]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "The most entries kept (OPLOG-6)."
  @spec max_entries() :: pos_integer()
  def max_entries, do: @max

  @doc "The PubSub topic an entry and an answer are broadcast on (OPLOG-5)."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "The file the log is kept in (OPLOG-7)."
  @spec path() :: Path.t()
  def path, do: Path.join(Elia.Workspace.data_dir(), @filename)

  @doc """
  OPLOG-3: an entry for a request that has just arrived, before its turn ends.
  Answers the entry's id, which `answer/3` fills in — or `nil` where the log is
  not running, so the request it belongs to is never failed by the log (OPLOG-8).
  """
  @spec record(binary(), :api | :page) :: integer() | nil
  def record(text, source) when is_binary(text) and source in @sources do
    call({:record, text, source}, nil)
  end

  @doc """
  OPLOG-3: the answer a request got, written over the entry `record/2` answered
  with. An id the log does not hold — one already dropped by the cap (OPLOG-6),
  or none at all — changes nothing.
  """
  @spec answer(integer() | nil, non_neg_integer(), binary()) :: :ok
  def answer(nil, _status, _reply), do: :ok

  def answer(id, status, reply) when is_integer(id) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:answer, id, status, reply})
    end

    :ok
  end

  # OPLOG-8: the request an entry belongs to is never failed by the log. A log
  # process that is not running, one that is mid-restart, and one that takes
  # longer than a call waits are all nothing to record into, which is an answer
  # of `nothing` rather than an exit out of the caller.
  defp call(message, nothing) do
    case Process.whereis(__MODULE__) do
      nil ->
        nothing

      pid ->
        try do
          GenServer.call(pid, message)
        catch
          :exit, _reason -> nothing
        end
    end
  end

  @doc """
  OPLOG-4: a request refused before any turn ran — an entry of its own, with no
  text, since none of the body was read, and the status and words it was refused
  with.
  """
  @spec refused(non_neg_integer(), binary(), :api | :page) :: :ok
  def refused(status, reply, source) when source in @sources do
    answer(record("", source), status, reply)
  end

  @doc "OPLOG-1: the entries, newest first — `[]` where the log is not running (OPLOG-8)."
  @spec list() :: [map()]
  def list, do: call(:list, [])

  @doc "OPLOG-9: empties the log, in memory and on disk, and tells every page."
  @spec clear() :: :ok
  def clear, do: call(:clear, :ok)

  @doc "OPLOG-5: subscribes the caller to every entry written and answered."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Elia.PubSub, @topic)

  @doc """
  OPLOG-7, OPLOG-8: the entries the file holds, newest first — `[]` for a file
  that is missing, unreadable or not of the stored shape, so a bad file costs the
  log and nothing else.
  """
  @spec load() :: [map()]
  def load do
    with {:ok, binary} <- File.read(path()),
         {:ok, entries} <- decode(binary) do
      Enum.take(entries, @max)
    else
      _none -> []
    end
  end

  @impl true
  def init(_opts) do
    entries =
      load()
      # OPLOG-3: an entry read back without an answer — a request whose turn was
      # still running when the app last stopped — carries the answer keys again,
      # empty, so a page can render it as one still running.
      |> Enum.map(fn entry ->
        %{status: nil, reply: nil}
        |> Map.merge(entry)
        |> Map.put(:id, next_id())
      end)

    {:ok, %{entries: entries}}
  end

  @impl true
  def handle_call({:record, text, source}, _from, state) do
    entry = new_entry(text, source)

    state = %{state | entries: Enum.take([entry | state.entries], @max)}

    write(state.entries)
    broadcast()

    {:reply, entry.id, state}
  end

  def handle_call(:list, _from, state), do: {:reply, state.entries, state}

  def handle_call(:clear, _from, state) do
    write([])
    broadcast()

    {:reply, :ok, %{state | entries: []}}
  end

  @impl true
  def handle_cast({:answer, id, status, reply}, state) do
    entries =
      Enum.map(state.entries, fn entry ->
        if entry.id == id, do: %{entry | status: status, reply: reply}, else: entry
      end)

    write(entries)
    broadcast()

    {:noreply, %{state | entries: entries}}
  end

  # OPLOG-2: an entry's id is its own and never repeats — the page keys its rows
  # by it, and `answer/3` finds the entry to fill in by it, so an id the log
  # handed out before it restarted landing on another entry is not possible.
  defp next_id, do: System.unique_integer([:positive])

  defp new_entry(text, source) do
    %{
      id: next_id(),
      at: DateTime.utc_now(),
      text: text,
      source: source,
      status: nil,
      reply: nil
    }
  end

  defp broadcast, do: Phoenix.PubSub.broadcast(Elia.PubSub, @topic, {:operator_log, :changed})

  # OPLOG-2, OPLOG-7: what is written, with a key the entry has nothing to say
  # about left out — the status and the reply of a request whose turn still runs.
  defp stored(entries) do
    Enum.map(entries, fn entry ->
      %{at: entry.at, text: entry.text, source: entry.source}
      |> put_if(entry.status, :status)
      |> put_if(entry.reply, :reply)
    end)
  end

  defp put_if(map, nil, _key), do: map
  defp put_if(map, value, key), do: Map.put(map, key, value)

  # OPLOG-7: a write renames a new file into place, as a saved chat's does
  # (STORE-2), so the file is never read half written. OPLOG-8: a write that
  # fails is dropped rather than raised.
  defp write(entries) do
    path = path()
    tmp = path <> ".tmp." <> Integer.to_string(:erlang.unique_integer([:positive]))

    try do
      File.mkdir_p(Path.dirname(path))

      case File.write(tmp, :erlang.term_to_binary(stored(entries))) do
        :ok -> File.rename(tmp, path)
        _error -> :ok
      end
    rescue
      _error -> :ok
    catch
      _kind, _reason -> :ok
    after
      # A write that did not rename its file away leaves nothing behind.
      File.rm(tmp)
    end

    :ok
  end

  # OPLOG-8: only a list of entries of the stored shape is read as a log.
  defp decode(binary) do
    case :erlang.binary_to_term(binary, [:safe]) do
      entries when is_list(entries) ->
        if Enum.all?(entries, &entry?/1), do: {:ok, entries}, else: :error

      _other ->
        :error
    end
  rescue
    _error -> :error
  catch
    _kind, _reason -> :error
  end

  # OPLOG-8: the stored shape, answer keys included — an entry whose status or
  # reply is of another kind would raise on the page, so the whole file reads as
  # empty instead (the keys are absent while a request's turn still runs).
  defp entry?(%{at: %DateTime{}, text: text, source: source} = entry)
       when is_binary(text) and source in @sources,
       do: status?(Map.get(entry, :status)) and reply?(Map.get(entry, :reply))

  defp entry?(_other), do: false

  defp status?(status), do: is_nil(status) or (is_integer(status) and status > 0)
  defp reply?(reply), do: is_nil(reply) or is_binary(reply)
end
