defmodule EliaWeb.EliaApiController do
  @moduledoc """
  The Elia API's one route (spec: `specs/elia-api.md`): `POST /api/elia` takes the
  caller's text and answers the operator's reply text (EAPI-1).

  The route is a door to one long-lived operator chat, whose tools manage chats
  and nothing else (`Elia.Api.Tools`, EAPI-5): a request is a user message in that
  chat and the reply is what it answers with, so every request continues the same
  conversation (EAPI-4). What a caller may reach is therefore exactly those tools
  — no command, no file, no terminal — and what the operator starts is a chat,
  which is where work happens. The turn itself is `Elia.Api.Operator`, which the
  `/operator` page's own text input goes through too, so a command given there is
  a request in every way but its source (OPLOG-10).

  The token of EAPI-2, the limit of EAPI-3 and the operator's chat of EAPI-4 are
  one entry of the settings database, read and written through `Elia.Api.Config`
  and shown on the settings page.

  Every request the route handles is written into the operator log, with the words
  it was answered with (spec: `specs/operator-log.md`, OPLOG-4) — so a request
  whose turn is still running, and a request refused before any turn ran, are
  both visible in the app while it happens (OPLOG-3).
  """

  use EliaWeb, :controller

  alias Elia.Api.{Config, Operator}
  alias Elia.OperatorLog

  @doc """
  EAPI-1: the request's body is the caller's text and the response's body is the
  operator's reply text.
  """
  def create(conn, _params) do
    {status, body} = handle(conn)

    conn
    |> put_resp_content_type("text/plain", "utf-8")
    |> send_resp(status, body)
  end

  # OPLOG-3, OPLOG-4: a request that reached the operator writes its entry in
  # `Elia.Api.Operator`, which is where the turn is; one refused before any turn
  # ran — for its token, or for a body that is empty or too long — writes an
  # entry of its own here, with the status and words it was refused with and no
  # text, since none of its body was read.
  defp handle(conn) do
    with :ok <- check_token(conn),
         {:ok, text} <- body_text(conn) do
      Operator.submit(text, :api)
    else
      {:refuse, status, message} ->
        OperatorLog.refused(status, message, :api)
        {status, message}
    end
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
  # The limit is read with the body, so a body over it is never held whole. The
  # words a refusal is answered with are `Elia.Api.Operator`'s, which the
  # `/operator` page refuses its own text with as well (OPLOG-10).
  defp body_text(conn) do
    limit = Config.max_text_bytes()

    case read_body(conn, length: limit + 1, read_length: limit + 1) do
      {:ok, body, _conn} ->
        text = body |> String.replace_invalid() |> String.trim()

        case Operator.check_text(text, byte_size(body)) do
          :ok -> {:ok, text}
          {:refuse, _status, _message} = refusal -> refusal
        end

      {:more, _partial, _conn} ->
        {:refuse, 422, Operator.too_long_message()}

      {:error, _reason} ->
        {:refuse, 400, "The request's body could not be read."}
    end
  end
end
