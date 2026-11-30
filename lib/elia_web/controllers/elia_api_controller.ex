defmodule EliaWeb.EliaApiController do
  @moduledoc """
  The Elia API's one route (spec: `specs/elia-api.md`): `POST /api/elia` takes the
  caller's text and answers the operator's reply text (EAPI-1).

  The route is a door to one long-lived operator chat, whose tools manage chats
  and nothing else (`Elia.Api.Tools`, EAPI-5): a request is a user message in that
  chat and the reply is what it answers with, so every request continues the same
  conversation (EAPI-4). What a caller may reach is therefore exactly those tools
  — no command, no file, no terminal — and what the operator starts is a chat,
  which is where work happens.

  The token of EAPI-2, the limit of EAPI-3 and the operator's chat of EAPI-4 are
  one entry of the settings database, read and written through `Elia.Api.Config`
  and shown on the settings page.
  """

  use EliaWeb, :controller

  alias Elia.Api.Config
  alias Elia.{Agent, Skills}

  # How long a request waits for the operator's turn before it answers that the
  # turn is still running (EAPI-1 has no streaming: a caller that wants more asks
  # again). The turn is not stopped by it; the next request finds the operator
  # busy (EAPI-6).
  @wait_ms :timer.seconds(120)

  @busy "The operator is still working on the last request; try again when it answers."

  @doc """
  EAPI-1: the request's body is the caller's text and the response's body is the
  operator's reply text.
  """
  def create(conn, _params) do
    {status, body} =
      with :ok <- check_token(conn),
           {:ok, text} <- body_text(conn),
           {:ok, reply} <- operator_reply(text) do
        {200, reply}
      else
        {:refuse, status, message} -> {status, message}
        # The operator's session could not be started at all, which is nobody's
        # request in particular: answered for rather than raised.
        other -> {503, "The operator's session is not available: #{inspect(other)}"}
      end

    conn
    |> put_resp_content_type("text/plain", "utf-8")
    |> send_resp(status, body)
  end

  # EAPI-2: the token, in the `x-elia-token` header, and nothing runs without it.
  defp check_token(conn) do
    expected = Config.token()
    given = conn |> get_req_header("x-elia-token") |> List.first()

    # A blank token — the settings page saving an empty one — matches nothing, so
    # every request is refused rather than every request let through.
    if is_binary(given) and expected != "" and Plug.Crypto.secure_compare(given, expected) do
      :ok
    else
      {:refuse, 401, "The x-elia-token header is missing or wrong."}
    end
  end

  # EAPI-3: an empty body, and one longer than the limit, are refused with 422.
  # The limit is read with the body, so a body over it is never held whole.
  defp body_text(conn) do
    limit = Config.max_text_bytes()

    case read_body(conn, length: limit + 1, read_length: limit + 1) do
      {:ok, body, _conn} ->
        text = body |> String.replace_invalid() |> String.trim()

        cond do
          # A body of blank space is empty too: it would be a user message with
          # nothing in it, which asks the operator for nothing.
          text == "" ->
            {:refuse, 422, "The request's body is empty."}

          byte_size(body) > limit ->
            {:refuse, 422, "The text is longer than #{limit} bytes."}

          true ->
            {:ok, text}
        end

      {:more, _partial, _conn} ->
        {:refuse, 422, "The text is longer than #{limit} bytes."}

      {:error, _reason} ->
        {:refuse, 400, "The request's body could not be read."}
    end
  end

  # EAPI-4, EAPI-6, EAPI-7: the request is a message in the one operator chat, and
  # the answer is the reply its turn ends with.
  defp operator_reply(text) do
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
        turn(id, text)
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

  defp turn(id, text) do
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

  defp no_words, do: "The operator finished its turn without a reply."
end
