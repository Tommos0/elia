defmodule EliaWeb.ChatForkTest do
  @moduledoc """
  The control a message carries and the chat choosing it opens
  (specs/chat-forks.md, FORK-1, FORK-8, FORK-9).
  """

  use EliaWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Elia.{Agent, FakeLLM, Store}
  alias Elia.LLM.Message

  @opening "Fork. Take the conversation from here and go another way with it."
  @second "and one more question"

  setup do
    start_supervised!(FakeLLM)

    id = Agent.new_id()

    # The chat this test saved and, should it have made one, the fork of it: a
    # fork is an ordinary saved chat (FORK-2), so nothing else removes it.
    on_exit(fn ->
      Agent.delete(id)
      for chat <- chats_of(@opening), do: Agent.delete(chat.id)
    end)

    # A question, a reply, a tool call with its result, and a second question.
    :ok =
      Store.save(id, [
        Message.user(@opening),
        %Message{role: :assistant, content: [Message.text("I had a look.")]},
        %Message{
          role: :assistant,
          content: [FakeLLM.tool_call("c1", "shell", %{"command" => "ls"})]
        },
        %Message{role: :tool, content: [Message.tool_result("c1", "a.txt")]},
        Message.user(@second)
      ])

    %{id: id}
  end

  # The chats holding this test's conversation: the one it saved and any fork of
  # it (FORK-2).
  defp chats_of(opening), do: Store.list(100) |> Enum.filter(&(&1.description == opening))

  # FORK-7: the fork this test's chat was forked into — its own title says so.
  defp fork_of, do: chats_of(@opening) |> Enum.find(&(&1.title =~ "(fork)"))

  defp fork_controls(html) do
    ~r/id="(fork-[^"]+)"/ |> Regex.scan(html) |> Enum.map(&List.last/1)
  end

  # FORK-1: a user message and an assistant reply each carry the control, and a
  # tool call carries none — one per message a chat forks at.
  test "a message and a reply carry the control, a tool card does not", %{conn: conn, id: id} do
    {:ok, view, _html} = live(conn, ~p"/c/#{id}")

    assert has_element?(view, "#fork-m0")
    assert has_element?(view, "#fork-m1-0")
    assert has_element?(view, "#fork-m4")
    # The message that is only a tool call, drawn as the tool's card.
    refute has_element?(view, "#fork-call-c1")

    assert view |> render() |> fork_controls() == ["fork-m0", "fork-m1-0", "fork-m4"]
  end

  # FORK-8, FORK-2, FORK-3: choosing the control opens the fork — a chat of its
  # own holding the conversation before the message chosen — and the message's
  # text is handed to that chat's box on the way there.
  test "choosing the control opens the fork", %{conn: conn, id: id} do
    before = Store.load(id)

    {:ok, view, _html} = live(conn, ~p"/c/#{id}")

    {:ok, fork_view, _html} =
      view |> element("#fork-m4") |> render_click() |> follow_redirect(conn)

    fork = fork_of()
    assert fork
    assert fork.description == @opening

    # FORK-3: the text of the message chosen goes to the fork's box — the box is
    # the browser's (UI-89), so what the server hands it is this event.
    assert_push_event(view, "chat:fork", %{id: fork_id, draft: draft})
    assert fork_id == fork.id
    assert draft == @second

    # FORK-8: the page the fork opened is the fork's own.
    assert page_title(fork_view) == "Elia - " <> fork.title
    assert has_element?(fork_view, "#transcript", "I had a look.")
    assert has_element?(fork_view, "#transcript", "shell")
    refute has_element?(fork_view, "#transcript", @second)

    # FORK-2: the original is what it was.
    assert Store.load(id) == before
  end

  # FORK-9: a message no chat forks at is refused, with what is wrong with it,
  # and nothing is saved.
  test "a message no chat forks at is refused with why", %{conn: conn, id: id} do
    {:ok, view, _html} = live(conn, ~p"/c/#{id}")

    # The message that is only a tool call, then one that isn't in the chat.
    view |> render_click("fork", %{"index" => "2"})
    assert has_element?(view, "#flash-error", "A chat forks at a message or a reply")

    view |> render_click("fork", %{"index" => "99"})
    assert has_element?(view, "#flash-error", "That message is not in this chat.")

    refute fork_of()
  end
end
