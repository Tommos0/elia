defmodule Elia.Api.Config do
  @moduledoc """
  What the Elia API's route reads, in one entry of the settings database
  (spec: `specs/elia-api.md`, EAPI-2, EAPI-3, EAPI-4; CONF-1): the token a
  request must carry, the size of text it may carry, and the one chat the
  operator is.

  The token and the operator's chat id are made the first time they are asked
  for and then kept, so a restart changes neither — the operator is the same
  conversation across one. The limit falls back to its default. A settings entry
  written before this change holds none of the three, so each is filled in on
  first read: nothing older has to be migrated, and a token stored blank stays
  blank, which refuses every caller (EAPI-2).
  """

  alias Elia.Agent

  # The settings entry all three are kept under.
  @key :elia_api

  # EAPI-3: the limit applied until the settings page sets another one — a
  # kilobyte of text is a spoken instruction many times over.
  @default_max_text_bytes 8_000

  @doc """
  The entry's key in the settings database.
  """
  @spec key() :: atom()
  def key, do: @key

  @doc """
  The default limit of EAPI-3.
  """
  @spec default_max_text_bytes() :: pos_integer()
  def default_max_text_bytes, do: @default_max_text_bytes

  @doc """
  EAPI-2: the token a request must carry in its `x-elia-token` header.
  """
  @spec token() :: binary()
  def token, do: get().token

  @doc """
  EAPI-3: how many bytes of text a request may carry.
  """
  @spec max_text_bytes() :: pos_integer()
  def max_text_bytes, do: get().max_text_bytes

  @doc """
  EAPI-4: the chat the operator is.
  """
  @spec operator_chat_id() :: binary()
  def operator_chat_id, do: get().operator_chat_id

  @doc """
  EAPI-4: the chat the operator is, as the settings hold it — `nil` when the
  API has never been used or configured. Nothing is generated for asking, so a
  session that asks this of a chat starts nothing and writes nothing.
  """
  @spec stored_operator_chat_id() :: binary() | nil
  def stored_operator_chat_id do
    case Elia.Settings.get(@key) do
      %{operator_chat_id: id} when is_binary(id) and id != "" -> id
      _none -> nil
    end
  end

  @doc """
  Stores what the settings page edits: the token of EAPI-2 and the limit of
  EAPI-3. A blank token is stored as it is, which refuses every request until a
  token is entered again.
  """
  @spec put(binary(), pos_integer()) :: :ok
  def put(token, max_text_bytes)
      when is_binary(token) and is_integer(max_text_bytes) and max_text_bytes > 0 do
    Elia.Settings.update(@key, %{}, fn stored ->
      stored
      |> complete()
      |> Map.merge(%{token: String.trim(token), max_text_bytes: max_text_bytes})
    end)

    :ok
  end

  @doc """
  The configuration as it is stored, with whatever is missing made now: the
  token and the operator chat's id are generated once and kept, and the limit
  falls back to its default. All three are built in one update (CONF-29), so two
  callers cannot both make one.
  """
  @spec get() :: %{token: binary(), max_text_bytes: pos_integer(), operator_chat_id: binary()}
  def get do
    case Elia.Settings.get(@key) do
      %{token: token, max_text_bytes: max, operator_chat_id: id}
      when is_binary(token) and is_integer(max) and max > 0 and is_binary(id) and id != "" ->
        %{token: token, max_text_bytes: max, operator_chat_id: id}

      _missing ->
        Elia.Settings.update(@key, %{}, &complete/1)
    end
  end

  defp complete(stored) when is_map(stored) do
    %{
      token: existing(stored[:token]) || new_token(),
      max_text_bytes: existing_limit(stored[:max_text_bytes]),
      operator_chat_id: existing(stored[:operator_chat_id]) || Agent.new_id()
    }
  end

  defp complete(_stored), do: complete(%{})

  defp existing(value) when is_binary(value) and value != "", do: value
  defp existing(_value), do: nil

  defp existing_limit(value) when is_integer(value) and value > 0, do: value
  defp existing_limit(_value), do: @default_max_text_bytes

  # A token is a secret on this machine: 24 random bytes, in a form that fits in
  # an HTTP header without quoting.
  defp new_token, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
end
