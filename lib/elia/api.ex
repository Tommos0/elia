defmodule Elia.Api do
  @moduledoc """
  The Elia API's own vocabulary (spec: `specs/elia-api.md`): the tools the
  operator's chat runs, and the marker a chat it starts carries.

  The operator is one chat, and which chat that is is kept in the settings
  (`Elia.Api.Config`, EAPI-4) — so a session started for it runs the operator's
  tools and no others (EAPI-5) whichever way it was started: by the route, by
  the user opening the chat from the settings page or the chat list, or by a
  chat resumed after a restart. A chat that is not the one the settings hold is
  an ordinary chat of the user's, with the ordinary tools.

  A chat the operator *starts* carries the marker of EAPI-14 in the task
  metadata a chat already has (STORE-16), and nothing else does — which is what
  tells it apart from a chat the user began. It carries no `parent_id`, so it is
  not a sub-task: `Elia.Store.load_task/1` is `nil` for it and the chat list
  does not nest it.
  """

  # EAPI-14: what a chat the operator starts records about where it came from.
  @marker %{origin: "elia_api"}

  @doc """
  The task metadata a chat the operator started carries (EAPI-14).
  """
  @spec marker() :: map()
  def marker, do: @marker

  @doc """
  Whether a chat's task metadata (STORE-16) is the marker of EAPI-14 — that is,
  whether the operator started that chat.
  """
  @spec marked?(map() | nil) :: boolean()
  def marked?(%{origin: "elia_api"}), do: true
  def marked?(_meta), do: false

  @doc """
  Whether `id` is the chat the operator is (EAPI-4, EAPI-5): the one the
  settings hold as the operator's. Read from the settings and nothing else, so
  asking starts no session and generates nothing.
  """
  @spec operator_chat?(binary()) :: boolean()
  def operator_chat?(id), do: id != nil and Elia.Api.Config.stored_operator_chat_id() == id

  @doc """
  The tools the operator's chat runs (EAPI-5): the chat-management toolset, and
  no other skill — no tool that runs a command, reads or writes a file, or opens
  a terminal.
  """
  @spec skills() :: [Elia.Skill.t()]
  def skills, do: [Elia.Skill.from_module(Elia.Api.Tools)]
end
