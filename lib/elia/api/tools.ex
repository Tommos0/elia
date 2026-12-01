defmodule Elia.Api.Tools do
  @moduledoc """
  The tools the Elia API's operator session runs (spec: `specs/elia-api.md`),
  which is the whole of what a caller reaches through the route.

  They manage chats and nothing else (EAPI-5): a chat is made in a named project
  with a task (EAPI-8), a project's chats are listed and one chat's state is
  read (EAPI-9, EAPI-10), a call a chat is waiting on is answered (EAPI-11), a
  follow-up is sent to a chat (EAPI-12), and a chat is stopped or marked done
  (EAPI-13). No tool here runs a command, reads or writes a file or opens a
  terminal — the work happens in the chat that is started, under that chat's own
  project, and never here.

  A chat made here carries the marker of EAPI-14 in a field of its own in what
  the store keeps (STORE-56), so it is told apart from a chat the user began
  (`Elia.Api`). Its task metadata is empty, so it is not a sub-task either:
  `Elia.Store.load_task/1` is `nil` for it and the chat list does not nest it.

  Nothing this module answers with is a change of its own: every operation is
  the one its own spec defines (SESS, APPR, ASK, DONE, STOP) and a refusal
  changes nothing. A tool that acts on a chat — sending to it, stopping it or
  marking it done — refuses the operator's own chat rather than obeying it
  (EAPI-18): a caller that reached it would be asking the operator to stop its
  own running turn or mark its own chat done. A tool that only reads a chat's
  state is not refused: reading the operator's own state is a caller's business,
  and refusing `answer_call` would stop a caller approving the operator's own
  `start_chat`.
  """

  @behaviour Elia.Skill

  alias Elia.{Agent, Projects, Store}
  alias Elia.LLM.Message

  # EAPI-9: how many of a project's chats one listing answers with.
  @listing 50

  @impl true
  def name, do: "elia_api"

  @impl true
  def description,
    do: "Operate Elia's chats for the Elia API: start one, read it, answer it, stop it."

  @impl true
  def instructions do
    """
    You are the operator behind the Elia API: a caller on this machine sends you \
    text and reads your reply as plain text. The chats of Elia are what you \
    manage, and that is the whole of your toolset — you run no command, read or \
    write no file and open no terminal.

    Answer fast: a caller is waiting on your reply, so nothing you do here may \
    take more than a few seconds. Anything that would is a chat rather than \
    work here — one `start_chat` with the request as its task, which needs the \
    project's name (use `list_projects` when the caller did not say, or you do \
    not know it) and the task in the caller's own words. Nothing here does work \
    at all, so a request for work to be done is a chat however quick it looks. \
    Then answer with that chat's id and stop: it works on its own from \
    the moment it starts, so never wait for it and never do the work yourself — \
    the caller checks on it later by asking you again.

    To follow a chat, use `chat_state` — its status, its title, its last message \
    and the calls it is waiting on — and `list_project_chats` for a project's \
    chats. A chat that is waiting for a call has it in `open_calls`, with what it \
    waits for: answer one with `answer_call`, `approve` true or false for an \
    approval, `answer` for a call that waits for words.

    `send_to_chat` adds a message to a chat that already exists, `stop_chat` ends \
    a chat's running turn, and `mark_chat_done` marks a chat finished once its \
    work has landed. A caller that asks again — how it is going, or what it is \
    waiting for — is asking for the chat as it is now: read it again with \
    `chat_state` rather than repeating what you said before.

    Keep the reply to a few sentences: the caller hears it spoken. Say which chat \
    you started and what it is doing, or what it is waiting for — the chat's id and \
    a line, and nothing more. Never repeat the task you gave the chat or the chat's \
    own words, and leave out the reasons and the detail: a longer explanation or a \
    report only when the caller asks for one.
    """
  end

  @impl true
  def tools do
    [
      %Elia.Tool{
        name: "list_projects",
        description:
          "List Elia's projects, each with its name, its id and the folder its chats " <>
            "work in. `start_chat` takes a project's name, so this is how to find one.",
        input_schema: %{"type" => "object", "properties" => %{}, "required" => []},
        # EAPI-5, EAPI-8: reading the projects changes nothing, so it never needs
        # approval (APPR-13).
        approval: :never,
        run: &list_projects/2
      },
      %Elia.Tool{
        name: "start_chat",
        description:
          "Start a new chat in a project with a task as its first message, and answer " <>
            "with the chat's id. The chat belongs to that project and works in that " <>
            "project's folder; it starts working at once.",
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "project" => %{
              "type" => "string",
              "description" => "The name (or id) of the project the chat belongs to"
            },
            "task" => %{
              "type" => "string",
              "description" => "What the chat is asked to do, in the caller's own words"
            }
          },
          "required" => ["project", "task"]
        },
        approval: :required,
        run: &start_chat/2
      },
      %Elia.Tool{
        name: "list_project_chats",
        description:
          "List a project's chats — the newest #{@listing} of them — newest first, each " <>
            "with its id, its title and whether it is marked done.",
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "project" => %{
              "type" => "string",
              "description" => "The name (or id) of the project whose chats to list"
            }
          },
          "required" => ["project"]
        },
        approval: :never,
        run: &list_project_chats/2
      },
      %Elia.Tool{
        name: "chat_state",
        description:
          "Read one chat's state: its status, its title, its last message and the calls " <>
            "it is waiting on, each with its call id and whether it awaits an approval " <>
            "or an answer.",
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "chat_id" => %{"type" => "string", "description" => "The chat's id"}
          },
          "required" => ["chat_id"]
        },
        approval: :never,
        run: &chat_state/2
      },
      %Elia.Tool{
        name: "answer_call",
        description:
          "Answer a call a chat is waiting on, by its call id: approve or deny an " <>
            "approval with `approve`, or give a call that awaits input its `answer`. A " <>
            "call id that is not open in that chat is refused and nothing changes.",
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "chat_id" => %{"type" => "string", "description" => "The chat the call is in"},
            "call_id" => %{
              "type" => "string",
              "description" => "The call's id, from `chat_state`"
            },
            "approve" => %{
              "type" => "boolean",
              "description" =>
                "true approves the call and false denies it, for one that awaits an approval"
            },
            "answer" => %{
              "type" => "string",
              "description" => "The answer, for a call that awaits one instead of an approval"
            }
          },
          "required" => ["chat_id", "call_id"]
        },
        approval: :required,
        run: &answer_call/2
      },
      %Elia.Tool{
        name: "send_to_chat",
        description:
          "Send a chat that already exists a message, as the user's next message. A chat " <>
            "still working on its last message refuses it.",
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "chat_id" => %{"type" => "string", "description" => "The chat to send it to"},
            "text" => %{"type" => "string", "description" => "The message"}
          },
          "required" => ["chat_id", "text"]
        },
        approval: :required,
        run: &send_to_chat/2
      },
      %Elia.Tool{
        name: "stop_chat",
        description: "Stop a chat's running turn, and everything that turn started.",
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "chat_id" => %{"type" => "string", "description" => "The chat to stop"}
          },
          "required" => ["chat_id"]
        },
        approval: :required,
        run: &stop_chat/2
      },
      %Elia.Tool{
        name: "mark_chat_done",
        description:
          "Mark a chat done, or reopen it, once its work has landed. A done chat can " <>
            "still be continued.",
        input_schema: %{
          "type" => "object",
          "properties" => %{
            "chat_id" => %{"type" => "string", "description" => "The chat to mark"},
            "done" => %{
              "type" => "boolean",
              "description" => "true (the default) marks the chat done, false reopens it"
            }
          },
          "required" => ["chat_id"]
        },
        approval: :required,
        run: &mark_chat_done/2
      }
    ]
  end

  ## EAPI-8: a chat in a named project with a task

  @doc """
  The `start_chat` tool (EAPI-8, EAPI-14): makes a chat in the project named, with
  `task` as its first message, and answers with its id. The chat exists before its
  session does, in that project, carrying the marker of EAPI-14 (STORE-56), so a
  start whose
  task is never sent leaves a chat the user can open and delete like any chat.
  """
  @spec start_chat(map(), map()) :: {:ok, binary()} | {:error, binary()}
  def start_chat(input, _ctx) do
    task = text(input["task"])

    with :ok <- check_present(task, "task"),
         {:ok, project} <- project(input["project"]) do
      id = Agent.new_id()

      :ok = Store.save(id, [], project: project.id, api_marker: Elia.Api.marker())

      # EAPI-14, STORE-56: the marker is saved before the session starts, and the
      # session reads it back from the chat's own field when it starts
      # (`Elia.Store.load_api_marker/1`) — so every save the chat makes keeps it,
      # where a session that did not hold it dropped it on the chat's first use.
      case Agent.ensure_started(id, project: project) do
        {:ok, _pid} ->
          # The task is the chat's first user message, and the chat works in its
          # project's folder (PROJ-9) as any chat of that project does.
          case Agent.send_message(id, task) do
            :ok ->
              {:ok, started(id, project)}

            {:error, :busy} ->
              {:error,
               "The chat #{id} exists but refused its first message. It is in project " <>
                 "#{project.name}; send the task with `send_to_chat`."}

            {:error, reason} ->
              {:error, "The chat #{id} exists but its first message failed: #{inspect(reason)}"}
          end

        {:error, reason} ->
          {:error, "The chat #{id} exists but its session did not start: #{inspect(reason)}"}
      end
    end
  end

  defp started(id, project) do
    Jason.encode!(%{"chat_id" => id, "project" => project.name, "status" => "working"})
  end

  @doc """
  The `list_projects` tool (EAPI-8): the projects, which is how a name is found
  for `start_chat`, each with its id, its folder and whether it is the default.
  """
  @spec list_projects(map(), map()) :: {:ok, binary()}
  def list_projects(_input, _ctx) do
    default = Projects.default()

    projects =
      for project <- Projects.list() do
        %{
          "name" => project.name,
          "id" => project.id,
          "folder" => project.folder,
          "default" => project.id == default.id
        }
      end

    {:ok, Jason.encode!(%{"projects" => projects})}
  end

  # The project a tool was given by name, id or folder. A name matches ignoring
  # case; the caller's own words are what a caller is given, so a near miss is
  # answered with the names there are rather than guessed at.
  defp project(name) do
    projects = Projects.list()
    wanted = text(name)

    found =
      if wanted == "" do
        nil
      else
        Enum.find(projects, &(String.downcase(&1.name) == String.downcase(wanted))) ||
          Enum.find(projects, &(&1.id == wanted)) ||
          Enum.find(projects, &(String.downcase(&1.folder) == String.downcase(wanted)))
      end

    case found do
      nil ->
        {:error,
         "There is no project called #{inspect(wanted)}. The projects are: " <>
           Enum.map_join(projects, ", ", & &1.name) <> "."}

      project ->
        {:ok, project}
    end
  end

  ## EAPI-9: a project's chats, and one chat's state

  @doc """
  The `list_project_chats` tool (EAPI-9): the chats of a named project, newest
  first, each with its id, its title and whether it is done.
  """
  @spec list_project_chats(map(), map()) :: {:ok, binary()} | {:error, binary()}
  def list_project_chats(input, _ctx) do
    with {:ok, project} <- project(input["project"]) do
      chats =
        for entry <- Store.list(@listing, where: Projects.chats_of(project)) do
          %{
            "chat_id" => entry.id,
            "title" => Map.get(entry, :title),
            "done" => Map.get(entry, :done, false),
            "created_at" => iso(Map.get(entry, :created_at))
          }
        end

      {:ok, Jason.encode!(%{"project" => project.name, "chats" => chats})}
    end
  end

  @doc """
  The `chat_state` tool (EAPI-9, EAPI-10): one chat's status, title, last message
  and open calls. A chat with no session running is read from what the store
  holds of it and is waiting for nothing — reading a chat never starts one, so
  nothing resumes a turn as a side effect of being asked about.
  """
  @spec chat_state(map(), map()) :: {:ok, binary()} | {:error, binary()}
  def chat_state(input, _ctx) do
    id = input["chat_id"]

    cond do
      not chat_id?(id) -> {:error, "chat_id must be a chat's id."}
      not Store.exists?(id) -> {:error, "There is no chat #{id}."}
      Agent.live?(id) -> {:ok, Jason.encode!(live_state(Agent.snapshot(id)))}
      true -> {:ok, Jason.encode!(saved_state(id))}
    end
  end

  defp live_state(snapshot) do
    %{
      "chat_id" => snapshot.id,
      "status" => Atom.to_string(snapshot.status),
      "done" => snapshot.done,
      "title" => snapshot.title || Store.title(snapshot.messages),
      "last_message" => last_text(snapshot.messages),
      "open_calls" => open_calls(snapshot)
    }
  end

  # STORE-31: a chat with no session running is idle, unless a restart cut a turn
  # of it short (RESUME-1), and nothing of it is waiting on a call.
  defp saved_state(id) do
    entry = Store.entry(id)

    %{
      "chat_id" => id,
      "status" => if(Map.get(entry, :interrupted, false), do: "interrupted", else: "idle"),
      "done" => Map.get(entry, :done, false),
      "title" => Map.get(entry, :title),
      "last_message" => last_text(Store.load(id)),
      "open_calls" => []
    }
  end

  # EAPI-10, SESS-34: the calls of the chat's last assistant message that the
  # session says it is waiting on, with what each waits for.
  defp open_calls(snapshot) do
    for call <- last_assistant_calls(snapshot.messages),
        status = Map.get(snapshot.tool_status, call.id),
        status in [:awaiting_approval, :awaiting_input] do
      %{
        "call_id" => call.id,
        "awaits" => if(status == :awaiting_approval, do: "approval", else: "answer")
      }
    end
  end

  defp last_assistant_calls(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value([], fn
      %Message{role: :assistant} = message ->
        case Message.tool_calls(message) do
          [] -> nil
          calls -> calls
        end

      _other ->
        nil
    end)
  end

  # EAPI-9: the last text of a chat — of its last message that has any, so a
  # message of tool results riding at the end doesn't hide the model's words.
  defp last_text(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn message ->
      case String.trim(Message.text_content(message)) do
        "" -> nil
        text -> text
      end
    end)
  end

  ## EAPI-11: answering an open call

  @doc """
  The `answer_call` tool (EAPI-11): approves (`approve: true`) or denies
  (`approve: false`) a call that awaits an approval, or answers one that awaits
  input with `answer`. A call id that is not open in that chat is refused and
  nothing changes.
  """
  @spec answer_call(map(), map()) :: {:ok, binary()} | {:error, binary()}
  def answer_call(input, _ctx) do
    id = input["chat_id"]
    call_id = input["call_id"]
    answer = input["answer"]
    approve = input["approve"]

    cond do
      not chat_id?(id) ->
        {:error, "chat_id must be a chat's id."}

      not is_binary(call_id) or String.trim(call_id) == "" ->
        {:error, "call_id must be the id of a call the chat is waiting on."}

      is_binary(answer) ->
        with :ok <- running(id), do: answer_with(id, call_id, answer)

      is_boolean(approve) ->
        with :ok <- running(id), do: decide(id, call_id, approve)

      true ->
        {:error,
         "Give `approve` true or false for a call that awaits an approval, or `answer` " <>
           "text for one that awaits an answer."}
    end
  end

  defp answer_with(id, call_id, answer) do
    case Agent.answer(id, call_id, answer) do
      :ok -> {:ok, "Answered call #{call_id} in chat #{id}."}
      {:error, :blank} -> {:error, "The answer must not be blank."}
      {:error, :not_pending} -> {:error, not_open(id, call_id)}
    end
  end

  defp decide(id, call_id, true) do
    case Agent.approve(id, call_id) do
      :ok -> {:ok, "Approved call #{call_id} in chat #{id}."}
      {:error, :not_pending} -> {:error, not_open(id, call_id)}
    end
  end

  defp decide(id, call_id, false) do
    case Agent.deny(id, call_id) do
      :ok -> {:ok, "Denied call #{call_id} in chat #{id}."}
      {:error, :not_pending} -> {:error, not_open(id, call_id)}
    end
  end

  defp not_open(id, call_id),
    do: "Chat #{id} is not waiting on call #{call_id}, so nothing was answered."

  ## EAPI-12: a follow-up message

  @doc """
  The `send_to_chat` tool (EAPI-12): sends a chat that exists the user's next
  message. A chat still working on its last message refuses it (SESS-3).
  """
  @spec send_to_chat(map(), map()) :: {:ok, binary()} | {:error, binary()}
  def send_to_chat(input, _ctx) do
    id = input["chat_id"]
    message = text(input["text"])

    with :ok <- check_present(message, "text"),
         :ok <- not_operator(id),
         :ok <- exists(id) do
      # SESS-3: the message is sent to the chat's session, which is started for it
      # when it isn't running — the same way the user's own message reaches a chat
      # that isn't open.
      {:ok, _pid} = Agent.ensure_started(id)

      case Agent.send_message(id, message) do
        :ok ->
          {:ok, "Sent to chat #{id}, which is working on it."}

        {:error, :busy} ->
          {:error,
           "Chat #{id} is still working on its last message, so the message was not " <>
             "sent; ask again when the chat is idle."}
      end
    end
  end

  ## EAPI-13: stopping a chat, and marking it done

  @doc """
  The `stop_chat` tool (EAPI-13): stops a chat's running turn, and everything
  that turn started (SESS-8, SESS-22). A chat with nothing running is answered
  for rather than refused.
  """
  @spec stop_chat(map(), map()) :: {:ok, binary()} | {:error, binary()}
  def stop_chat(input, _ctx) do
    id = input["chat_id"]

    with :ok <- not_operator(id),
         :ok <- exists(id) do
      # SESS-8: a turn is stopped through the session running it. A chat with no
      # session, and one that is idle, has nothing running to stop.
      if Agent.live?(id) and Agent.snapshot(id).status != :idle do
        :ok = Agent.stop(id)
        {:ok, "Stopped what chat #{id} was doing."}
      else
        {:ok, "Chat #{id} was not running, so there was nothing to stop."}
      end
    end
  end

  @doc """
  The `mark_chat_done` tool (EAPI-13, DONE-1): marks a chat done, or reopens it
  with `done: false`. A done chat can still be continued (DONE-9).
  """
  @spec mark_chat_done(map(), map()) :: {:ok, binary()} | {:error, binary()}
  def mark_chat_done(input, _ctx) do
    id = input["chat_id"]
    done = if is_boolean(input["done"]), do: input["done"], else: true

    with :ok <- not_operator(id),
         :ok <- exists(id) do
      case Agent.set_done(id, done) do
        {:ok, true} -> {:ok, "Chat #{id} is marked done. It can still be continued."}
        {:ok, false} -> {:ok, "Chat #{id} is open again."}
      end
    end
  end

  ## Checks

  # EAPI-18: the operator's own chat is not one a tool is for — a caller that
  # named it would be asking the operator to stop its own running turn or mark
  # its own chat done, which is the caller's mistake rather than an operation.
  # Refused before anything is read or started for it, so nothing changes.
  defp not_operator(id) do
    if Elia.Api.operator_chat?(id) do
      {:error,
       "Chat #{id} is the operator's own chat, the one these tools belong to, so it was " <>
         "not changed; name the chat the work is in."}
    else
      :ok
    end
  end

  defp chat_id?(id), do: is_binary(id) and Store.valid_id?(id) and id != ""

  # A chat that isn't there is refused before anything is started for it, so a
  # typo makes no chat.
  defp exists(id) do
    cond do
      not chat_id?(id) -> {:error, "chat_id must be a chat's id."}
      not Store.exists?(id) -> {:error, "There is no chat #{inspect(id)}."}
      true -> :ok
    end
  end

  # EAPI-11, SESS-34: whether the chat has a session to be waiting in at all.
  defp running(id) do
    if Agent.live?(id),
      do: :ok,
      else: {:error, "Chat #{id} is not running, so nothing is open in it."}
  end

  defp check_present(text, _field) when is_binary(text) and text != "", do: :ok
  defp check_present(_text, field), do: {:error, "#{field} must not be blank"}

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""

  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp iso(_at), do: nil
end
