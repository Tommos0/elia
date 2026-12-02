defmodule Elia.Api.Operator do
  @moduledoc """
  The operator's turn: a text is a user message in the one long-lived operator
  chat, a turn runs to its end, and the reply is what that turn's last assistant
  message says (spec: `specs/elia-api.md`, EAPI-4, EAPI-6, EAPI-7).

  Both doors to it come through here — the route a caller posts to, and the
  `/operator` page's own text input (spec: `specs/operator-log.md`, OPLOG-10) —
  so a command given from the page is a request in every way but its source: the
  same session, the same limit (EAPI-3) and the same refusal while a turn is
  still running (EAPI-6). An entry is written for it before the turn starts and
  its answer filled in after, so the log shows a request as running while it is
  (OPLOG-3). What a caller is answered with is bounded whatever the turn wrote
  (EAPI-21): the first sentences within the bound, while the operator's own chat
  keeps the whole of the reply.
  """

  alias Elia.Api.Config
  alias Elia.{Agent, OperatorLog, Skills}

  # How long a request waits for the operator's turn before it answers that the
  # turn is still running (EAPI-1 has no streaming: a caller that wants more asks
  # again). The turn is not stopped by it; the next request finds the operator
  # busy (EAPI-6).
  @wait_ms :timer.seconds(120)

  @busy "The operator is still working on the last request; try again when it answers."

  # EAPI-21: how much of the operator's reply a caller is answered with — three
  # sentences and 400 characters, whichever it reaches first.
  @reply_sentences 3
  @reply_chars 400
  # EAPI-21: the `…` that marks a cut is inside the bound rather than past it, so
  # a cut reply's own text has one character less to spend.
  @reply_mark "…"
  @reply_room @reply_chars - 1
  # EAPI-21: the marks that close a sentence's own text — a reply that ends a
  # bold or a quoted sentence keeps them with it.
  @closing ["*", "_", "`", "\"", "'", ")", "]", "”", "’"]

  @doc "The words a request gets while the operator's turn is still running (EAPI-6)."
  @spec busy_message() :: binary()
  def busy_message, do: @busy

  @doc """
  EAPI-3, OPLOG-10: whether a text may be given at all — an empty one, and one
  longer than the configured limit, are refused with 422 and the words the route
  answers with. `size` is what is measured where the text given and the body that
  carried it differ, as they do on the route, whose limit is on the body.
  """
  @spec check_text(binary(), non_neg_integer() | nil) :: :ok | {:refuse, 422, binary()}
  def check_text(text, size \\ nil)

  def check_text(text, size) when is_binary(text) do
    limit = Config.max_text_bytes()
    size = size || byte_size(text)

    cond do
      # A text of blank space is empty too: it would be a user message with
      # nothing in it, which asks the operator for nothing.
      String.trim(text) == "" -> {:refuse, 422, "The request's body is empty."}
      size > limit -> {:refuse, 422, too_long_message()}
      true -> :ok
    end
  end

  @doc "EAPI-3: the words a text over the limit is refused with."
  @spec too_long_message() :: binary()
  def too_long_message, do: "The text is longer than #{Config.max_text_bytes()} bytes."

  @doc """
  EAPI-21: what a caller is answered with, whatever the operator wrote — the
  reply's first sentences within the bound, the `…` that marks a cut inside it:
  cut at the end of the last sentence that fits, at a space where no sentence
  ends within the bound, and at the bound itself where there is no space, so a
  word is split only where there is nothing to cut at. A reply already within the
  bound is answered as it is, and the operator's own chat keeps the whole of what
  it wrote (EAPI-4).
  """
  @spec bound(binary()) :: binary()
  def bound(reply) when is_binary(reply) do
    text = String.trim(reply)

    if within?(text), do: text, else: cut(text)
  end

  @doc """
  EAPI-4, OPLOG-3: the text is given to the operator, in an entry of the log of
  its own, and the words it answers with — the bound of EAPI-21 applied — are
  written into that entry. Answers the status and the words the door it came
  through is to answer with.
  """
  @spec submit(binary(), :api | :page) :: {non_neg_integer(), binary()}
  def submit(text, source) when is_binary(text) and source in [:api, :page] do
    id = OperatorLog.record(text, source)
    {status, body} = turn(text) |> answer()
    OperatorLog.answer(id, status, body)

    {status, body}
  end

  defp answer({:refuse, status, message}), do: {status, message}
  defp answer({:ok, reply}), do: {200, bound(reply)}
  # The operator's session could not be started at all, which is nobody's request
  # in particular: answered for rather than raised.
  defp answer(other), do: {503, "The operator's session is not available: #{inspect(other)}"}

  # EAPI-4, EAPI-6, EAPI-7: the request is a message in the one operator chat,
  # and the answer is the reply its turn ends with.
  defp turn(text) do
    id = Config.operator_chat_id()

    # EAPI-4, EAPI-5: the chat is an ordinary one, whose session runs the
    # operator's tools and no other skill — so no command, no file and no
    # terminal is in reach of a request. They are named here (SKILL-14), and a
    # session also puts them in place for the chat the settings hold
    # (`Elia.Api`, `Elia.Agent.Session`), so the same tools govern the session the
    # user's own click starts on this chat.
    opts = [loop_opts: [skills: Elia.Api.skills()]]

    with {:ok, _pid} <- Agent.ensure_started(id, opts) do
      # EAPI-6, SESS-3: a turn of the operator's still running — the one an
      # earlier request started, which did not answer within the wait — is
      # refused, so no request queues behind another.
      if Agent.snapshot(id).status == :idle do
        approve_tools(id)
        run(id, text)
      else
        {:refuse, 409, @busy}
      end
    end
  end

  # EAPI-7: the operator's tools pause for no approval of the user's, so a turn
  # ends in a reply rather than in a wait. A tool that never needs approval is
  # not approvable at all, which is not a failure — it needs nothing.
  defp approve_tools(id) do
    for tool <- Skills.tools(Skills.resolve(Elia.Api.skills(), nil)) do
      Agent.set_auto_approve(id, tool.name, true)
    end
  end

  defp run(id, text) do
    Agent.subscribe(id)

    try do
      case Agent.send_message(id, text) do
        :ok -> await(id, System.monotonic_time(:millisecond) + @wait_ms)
        {:error, :busy} -> {:refuse, 409, @busy}
      end
    after
      Agent.unsubscribe(id)
    end
  end

  # The turn's end is the reply (EAPI-1, EAPI-7). EAPI-7 makes the two waits on a
  # user — an approval and an answer — impossible in this chat; one that arrives
  # anyway is answered for rather than passed off as a reply.
  defp await(id, deadline) do
    receive do
      {:agent, ^id, {:status, :idle}} ->
        reply(id)

      {:agent, ^id, {:status, status}} when status in [:awaiting_approval, :awaiting_input] ->
        {:refuse, 503,
         "The operator is waiting on a call in its own chat (#{status}), so it has no reply yet."}

      {:agent, ^id, {:status, :paused}} ->
        {:refuse, 503, "The operator's turn is paused at a limit in its own chat."}

      _other ->
        await(id, deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        {:refuse, 504, "The operator is still working on it; ask again for its reply."}
    end
  end

  # The operator's own last words of this turn: the chat holds every earlier
  # request and reply, so the reply is looked for after the request's own message
  # and is never a caller's words handed back, nor an earlier turn's (EAPI-1). A
  # turn that ended without words is answered for as such, so a caller is never
  # handed a body that is not the operator's.
  defp reply(id) do
    turn =
      id
      |> Agent.snapshot()
      |> Map.fetch!(:messages)
      |> Enum.reverse()
      |> Enum.split_while(&(&1.role != :user))
      |> elem(0)

    {:ok, Enum.find_value(turn, &reply_text/1) || no_words()}
  end

  defp reply_text(%Elia.LLM.Message{role: :assistant} = message) do
    case message |> Elia.LLM.Message.text_content() |> String.trim() do
      "" -> nil
      text -> text
    end
  end

  defp reply_text(_message), do: nil

  # EAPI-21: a reply is within the bound when it holds at most the characters
  # and at most the sentences.
  defp within?(text) do
    String.length(text) <= @reply_chars and
      length(sentence_ends(String.graphemes(text))) <= @reply_sentences
  end

  # EAPI-21: the reply cut to the bound, the cut marked with `…` — which is
  # inside the bound, so the kept text has room for it.
  defp cut(text) do
    kept = text |> String.slice(0, keep(String.graphemes(text))) |> String.trim_trailing()

    if String.ends_with?(kept, @reply_mark), do: kept, else: kept <> @reply_mark
  end

  # EAPI-21: how much of the reply is kept — the end of the third sentence while
  # it fits, otherwise the last sentence end within the room the mark leaves. A
  # reply with no sentence end within it is cut at the last space before that
  # room, and at the room's end where there is no space.
  defp keep(graphemes) do
    ends = sentence_ends(graphemes)
    third = Enum.at(ends, @reply_sentences - 1)

    if third != nil and third <= @reply_room do
      third
    else
      last_within(ends) || space_before(graphemes) || @reply_room
    end
  end

  defp last_within(ends), do: ends |> Enum.filter(&(&1 <= @reply_room)) |> List.last()

  defp space_before(graphemes) do
    graphemes
    |> Enum.with_index(1)
    |> Enum.filter(fn {grapheme, at} -> at <= @reply_room and String.trim(grapheme) == "" end)
    |> Enum.map(fn {_grapheme, at} -> at end)
    |> List.last()
  end

  # EAPI-21: where a sentence ends — how much of the reply is kept up to and
  # including each `.`, `!`, `?` or `…` that a space or the reply's end follows,
  # a list marker being no sentence end. A markdown reply's closing marks are
  # kept with the sentence rather than cut off it, so `**Oorzaak.**` ends after
  # its `**`.
  defp sentence_ends(graphemes) do
    graphemes
    |> Enum.with_index(1)
    |> Enum.filter(fn {grapheme, at} ->
      grapheme in [".", "!", "?", "…"] and not list_number?(graphemes, at)
    end)
    |> Enum.map(fn {_grapheme, at} -> at + closing_run(graphemes, at) end)
    |> Enum.filter(&break_after?(graphemes, &1))
  end

  # EAPI-21: `1.` at the head of a line — indented or not — opens a list item
  # rather than ending a sentence: a numbered list is one of the shapes a long
  # reply takes. The number is a short one, so a reply that opens `2024.` is a
  # sentence and not a list.
  defp list_number?(graphemes, at) do
    {digits, before} =
      graphemes |> Enum.take(at - 1) |> Enum.reverse() |> Enum.split_while(&digit?/1)

    digits != [] and length(digits) <= 2 and line_head?(before)
  end

  defp line_head?(before) do
    case Enum.drop_while(before, &(&1 in [" ", "\t"])) do
      [] -> true
      ["\n" | _rest] -> true
      ["\r\n" | _rest] -> true
      _text -> false
    end
  end

  defp digit?(grapheme), do: grapheme >= "0" and grapheme <= "9"

  defp closing_run(graphemes, at) do
    graphemes |> Enum.drop(at) |> Enum.take_while(&(&1 in @closing)) |> length()
  end

  defp break_after?(graphemes, stop) do
    case Enum.at(graphemes, stop) do
      nil -> true
      next -> String.trim(next) == ""
    end
  end

  defp no_words, do: "The operator finished its turn without a reply."
end
