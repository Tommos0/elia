defmodule Elia.Fork do
  @moduledoc """
  Forking a chat at a message (FORK-1, FORK-2): a new saved chat holding a copy
  of the original's conversation up to the chosen message, with the original's
  project, per-chat settings (FORK-4) and a title marked as a fork (FORK-7), and
  — for a fork taken at a user message — that message's text, which the new
  chat's box is given (FORK-3).

  The copy is taken from the chat's session snapshot, so it is the history the
  chat is showing rather than the one its file last held, and the new chat's
  file is written before anything opens it, so the session that opens it loads
  those settings from it (SESS-41).
  """

  alias Elia.Agent
  alias Elia.LLM.Message
  alias Elia.Store

  # FORK-7: the mark a fork's title carries, so the chat list tells a fork and
  # the chat it came from apart.
  @mark " (fork)"

  # TITLE-2: the length a title is cut to, mark included, so a fork of a long
  # title still ends in the mark.
  @title_length 60

  @doc """
  A fork of the chat `id` at the message at `index`: `{:ok, fork}` with the new
  chat's `id` and the `draft` its message box is to hold (FORK-2 to FORK-7).

  `{:error, message}` for a message a chat does not fork at (FORK-9), saying
  why; nothing is saved and the chat is unchanged either way.
  """
  @spec create(binary(), integer()) ::
          {:ok, %{id: binary(), draft: binary()}} | {:error, binary()}
  def create(id, index) do
    case Agent.ensure_started(id) do
      {:ok, _pid} -> fork(Agent.snapshot(id), index)
      {:error, reason} -> {:error, "That chat could not be read: #{inspect(reason)}"}
    end
  end

  defp fork(snapshot, index) do
    with {:ok, message} <- at(snapshot.messages, index),
         :ok <- forkable?(message) do
      {messages, draft} = copy(snapshot.messages, index, message)
      fork_id = Agent.new_id()

      :ok = Store.save(fork_id, messages, save_opts(snapshot))

      {:ok, %{id: fork_id, draft: draft}}
    end
  end

  # FORK-9: an index that names no message of the chat. A negative one names
  # none either, though the list would count it back from the end.
  defp at(messages, index) when index >= 0 do
    case Enum.at(messages, index) do
      %Message{} = message -> {:ok, message}
      _none -> {:error, "That message is not in this chat."}
    end
  end

  defp at(_messages, _index), do: {:error, "That message is not in this chat."}

  # FORK-1, FORK-9: the messages a chat forks at — the user's own message and
  # the assistant's reply — and not a tool call, nor a message the harness wrote
  # (UI-73), which is no part of the conversation the user had. An assistant
  # message with no text of its own is a tool call and nothing else: the
  # transcript draws it as the tool's card, with no control on it (FORK-1).
  defp forkable?(%Message{role: :user, meta: %{harness: true}}),
    do: {:error, "That is not a message of the conversation."}

  defp forkable?(%Message{role: :assistant} = message) do
    if message |> Message.text_content() |> String.trim() == "",
      do: {:error, "A chat forks at a message or a reply, not at a tool call."},
      else: :ok
  end

  defp forkable?(%Message{role: :user}), do: :ok

  defp forkable?(%Message{}),
    do: {:error, "A chat forks at a message or a reply, not at a tool call."}

  # FORK-3: the user's message is the point the conversation is taken back to,
  # so the copy ends before it and its text is what the new chat's box holds; a
  # reply is part of the conversation that was had, so the copy ends with it,
  # messages whole — a reply that called a tool and never got its result takes
  # that call with it, and the app's existing handling of an unanswered call
  # (SESS-21) applies when the fork is opened.
  defp copy(messages, index, %Message{role: :user} = message),
    do: {Enum.take(messages, index), Message.user_text(message)}

  defp copy(messages, index, %Message{role: :assistant}),
    do: {Enum.take(messages, index + 1), ""}

  # FORK-4: the new chat's file holds the original's per-chat settings, so the
  # session that opens it loads them (SESS-41) — the model it pinned, its
  # effort, its jail, its auto-approved tools, its network setting and its turn
  # limits — and the original's project. FORK-5: no working directory, so it
  # starts in its workspace root (WD-1, STORE-46).
  defp save_opts(snapshot) do
    settings = snapshot.settings

    [
      project: snapshot.project.id,
      title: fork_title(snapshot),
      model: settings.model,
      auto_approve: settings.auto_approve,
      jail: settings.jail,
      network: settings.network,
      limits: settings.limits,
      effort: settings.effort
    ]
  end

  # FORK-7: the original's title — its own (TITLE-1) or the one derived from its
  # first user message (STORE-7) — with the mark, cut to the length a title is
  # cut to (TITLE-2) with the mark kept whole.
  defp fork_title(snapshot) do
    snapshot
    |> title()
    |> String.slice(0, @title_length - String.length(@mark))
    |> Kernel.<>(@mark)
    |> Store.shape_title()
  end

  defp title(%{title: title}) when is_binary(title) and title != "", do: title
  defp title(%{messages: messages}), do: Store.title(messages)
end
