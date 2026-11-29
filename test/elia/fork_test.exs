defmodule Elia.ForkTest do
  @moduledoc """
  Forking a chat at a message: what a fork holds, what it inherits and what it
  refuses (specs/chat-forks.md, FORK-2 to FORK-7, FORK-9).
  """

  use ExUnit.Case, async: false

  alias Elia.{Agent, Fork, Store, Terminal, Workdir, Worktrees}
  alias Elia.LLM.Message

  @opening "Fork me. Take the conversation from here and go another way with it."
  @second "and now the second question"

  setup do
    start_supervised!(Elia.FakeLLM)
    :ok
  end

  # The conversation every fork here is taken from: a question, a reply, a tool
  # call with its result, and a second question.
  defp conversation do
    [
      Message.user(@opening),
      %Message{role: :assistant, content: [Message.text("I had a look.")]},
      %Message{
        role: :assistant,
        content: [Elia.FakeLLM.tool_call("c1", "shell", %{"command" => "ls"})]
      },
      %Message{role: :tool, content: [Message.tool_result("c1", "a.txt")]},
      Message.user(@second)
    ]
  end

  # The saved chat the forks are taken from, deleted with the test, plus a fork's
  # own chat (FORK-9: a refused fork saves nothing).
  defp save_chat(opts \\ []) do
    id = Agent.new_id()
    :ok = Store.save(id, conversation(), opts)
    on_exit(fn -> Agent.delete(id) end)
    id
  end

  defp fork_at(id, index) do
    assert {:ok, fork} = Fork.create(id, index)
    on_exit(fn -> Agent.delete(fork.id) end)
    fork
  end

  # FORK-9: the chats of this test's conversation — the one saved and, had a
  # fork been made, its fork — told apart from every other chat by the first
  # message they all start with (STORE-10).
  defp the_conversations do
    Store.list(100) |> Enum.filter(&(&1.description == @opening))
  end

  ## What a fork is (FORK-2, FORK-3)

  # FORK-2, FORK-3: a fork at a user message holds the conversation before it,
  # hands that message's text back for the fork's box, and leaves the original
  # as it was.
  test "a fork at a user message copies the conversation before it" do
    id = save_chat()
    before = Store.load(id)

    fork = fork_at(id, 4)

    refute fork.id == id
    # FORK-3: the message chosen is the fork's own, to put in its box.
    assert fork.draft == @second
    # FORK-2: the copy ends before it, and the original is untouched.
    assert Store.load(fork.id) == Enum.take(before, 4)
    assert Store.load(id) == before
  end

  # FORK-3: a fork at an assistant reply holds the conversation through it and
  # leaves the fork's box empty.
  test "a fork at a reply copies the conversation through it" do
    id = save_chat()
    before = Store.load(id)

    fork = fork_at(id, 1)

    assert fork.draft == ""
    assert Store.load(fork.id) == Enum.take(before, 2)
    assert Store.load(id) == before
  end

  # FORK-1, FORK-3: a fork at the first message of a chat that has nothing
  # before it is a chat with an empty history and that message in its box.
  test "a fork at the first message is an empty chat holding it" do
    id = save_chat()

    fork = fork_at(id, 0)

    assert fork.draft == @opening
    assert Store.load(fork.id) == []
  end

  ## What it inherits (FORK-4 to FORK-7)

  # FORK-4: the fork holds the original's per-chat settings and project, and its
  # session reads them from its own file (SESS-41).
  test "a fork holds the original's settings and project" do
    id =
      save_chat(
        project: "harness",
        model: %{provider: "anthropic", model: "claude-configured"},
        auto_approve: ["shell"],
        jail: false,
        network: %{mode: :allowlist, hosts: ["example.com"]},
        limits: %{max_steps: 7},
        effort: "high"
      )

    fork = fork_at(id, 1)

    assert Store.load_model(fork.id) == Store.load_model(id)
    assert Store.load_effort(fork.id) == "high"
    assert Store.load_jail(fork.id) == false
    assert Store.load_auto_approve(fork.id) == ["shell"]
    assert Store.load_network(fork.id) == Store.load_network(id)
    assert Store.load_limits(fork.id).max_steps == 7
    assert Store.load_project(fork.id) == Store.load_project(id)

    # The fork's own session takes those up: it is the same chat the original is.
    {:ok, _pid} = Agent.ensure_started(fork.id)
    settings = Agent.snapshot(fork.id).settings
    assert settings.jail == false
    assert settings.auto_approve == ["shell"]
    assert settings.limits.max_steps == 7
    assert settings.effort == "high"
  end

  # FORK-5: the fork starts in its workspace root — the original's working
  # directory is not its own (WD-1, STORE-46).
  test "a fork starts in its workspace root" do
    workspace = Application.fetch_env!(:elia, :workspace)
    sub = Path.join(workspace, "fork-sub")
    File.mkdir_p!(sub)
    on_exit(fn -> File.rm_rf!(sub) end)

    id = save_chat(cwd: sub)
    assert Store.load_cwd(id) == sub

    fork = fork_at(id, 1)

    assert Store.load_cwd(fork.id) == nil

    {:ok, _pid} = Agent.ensure_started(fork.id)
    assert Agent.cwd(fork.id) == Workdir.real_root(workspace)
  end

  # FORK-6: the fork is an open chat with no sub-task metadata, no terminal and
  # no worktree of its own.
  test "a fork is open, and no sub-task, terminal or worktree" do
    id = save_chat(done: true, task: %{parent_id: Agent.new_id(), started_at: DateTime.utc_now()})

    fork = fork_at(id, 1)

    assert Store.load_done(fork.id) == false
    assert Store.load_task(fork.id) == nil
    assert Terminal.fetch(fork.id) == :error
    refute Worktrees.exists?(fork.id)
    # The original keeps its own: a fork changes nothing about it.
    assert Store.load_done(id) == true
    assert Store.load_task(id) != nil
  end

  # FORK-7: the fork's title is the original's with a mark saying it is a fork,
  # whether the title was the chat's own (STORE-32) or derived from its first
  # message (STORE-7, TITLE-1).
  test "a fork's title says it is a fork" do
    id = save_chat(title: "Forking a chat")
    assert fork_at(id, 1) |> Map.fetch!(:id) |> Store.chat_title() == "Forking a chat (fork)"

    other = save_chat()
    assert fork_at(other, 1) |> Map.fetch!(:id) |> Store.chat_title() =~ "(fork)"

    assert Store.chat_title(fork_at(other, 1).id) ==
             "Fork me. Take the conversation from here and go anoth (fork)"

    # The original's own title is not the fork's.
    assert Store.chat_title(id) == "Forking a chat"

    # TITLE-2: a title is one line of at most 60 characters, mark included.
    long = save_chat(title: String.duplicate("a", 80))
    title = Store.chat_title(fork_at(long, 1).id)
    assert String.length(title) == 60
    assert String.ends_with?(title, " (fork)")
  end

  ## What it refuses (FORK-9)

  # FORK-9: a message a chat does not fork at — a tool call, the harness's own
  # note (UI-73) — and an index that names no message of the chat are refused,
  # and a refused fork saves nothing.
  test "a message no chat forks at is refused and saves nothing" do
    id = save_chat()
    before = the_conversations()

    for index <- [2, 3, 5, 99, -1] do
      assert {:error, message} = Fork.create(id, index)
      assert message =~ ~r/message|conversation/
    end

    assert the_conversations() == before
    # The chat itself is what it was.
    assert Store.chat_title(id) == String.slice(@opening, 0, 60)
    assert length(Store.load(id)) == 5
  end

  # FORK-9, UI-73: a note the harness wrote is no part of the conversation the
  # user had, so no chat forks at it.
  test "a message the harness wrote is refused" do
    id = Agent.new_id()
    on_exit(fn -> Agent.delete(id) end)

    :ok =
      Store.save(id, [
        Message.user(@opening),
        Message.harness("The app restarted while this tool was running.")
      ])

    assert {:error, _message} = Fork.create(id, 1)
    assert the_conversations() == [Store.entry(id)]
  end
end
