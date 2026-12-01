defmodule EliaWeb.OperatorLive do
  @moduledoc """
  The Operator log page (spec: `specs/operator-log.md`): every request the Elia
  API's route handled, newest first and live, with a text input that gives the
  operator a command of its own.

  The page is a window on the route rather than a second door to the machine
  (OPLOG-10): what a command given here reaches is what a request reaches, which
  is the operator's chat-management tools and nothing else (EAPI-5). Its answer
  is not held on the page either — it is written into the log and reaches the page
  as any answer does (OPLOG-3, OPLOG-5).
  """

  use EliaWeb, :live_view

  alias Elia.Api.Operator
  alias Elia.OperatorLog

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: OperatorLog.subscribe()

    {:ok,
     socket
     |> assign(page_title: "Operator", text: "", notice: nil)
     |> refresh()}
  end

  # OPLOG-10: the box's own text is the server's too, so the empty text a send
  # assigns is a change the browser is told about; a textarea assigned the value
  # it already had would keep what the user typed in it.
  def handle_event("draft", %{"text" => text}, socket) do
    {:noreply, assign(socket, text: text)}
  end

  # OPLOG-9
  @impl true
  def handle_event("clear", _params, socket) do
    OperatorLog.clear()

    {:noreply, refresh(socket)}
  end

  # OPLOG-10, OPLOG-11: the text is given the way a request's text is, in a task
  # of its own so the turn never holds the page, and the busy refusal a request
  # gets is written into the log rather than into the page.
  def handle_event("send", %{"text" => text}, socket) do
    text = String.trim(text)

    case Operator.check_text(text) do
      :ok ->
        Task.Supervisor.start_child(Elia.Agent.TaskSupervisor, fn ->
          Operator.submit(text, :page)
        end)

        {:noreply, assign(socket, text: "", notice: nil)}

      {:refuse, status, message} ->
        OperatorLog.refused(status, message, :page)

        {:noreply, assign(socket, notice: message)}
    end
  end

  # OPLOG-5: an entry written and an answer filled in both land here.
  @impl true
  def handle_info({:operator_log, _change}, socket), do: {:noreply, refresh(socket)}

  # Every page is subscribed to the activity topic, so this one sees a chat's
  # status too (UI-47, `EliaWeb.ChatList`); it has nothing to say about one.
  def handle_info(_message, socket), do: {:noreply, socket}

  # OPLOG-1
  defp refresh(socket) do
    entries = OperatorLog.list()

    assign(socket, entries: entries, count: length(entries))
  end

  # OPLOG-2: the time the request arrived, in UTC as the log keeps it.
  defp at(%DateTime{} = time), do: Calendar.strftime(time, "%Y-%m-%d %H:%M:%S")

  defp source_label(:page), do: "page"
  defp source_label(:api), do: "caller"

  # OPLOG-3: a request whose turn is still running says so rather than showing no
  # answer at all.
  defp answer_label(nil), do: "running…"
  defp answer_label(status), do: Integer.to_string(status)

  # A request whose turn is still running has no answer yet, so it is not shown
  # in the colour of one that was refused.
  defp answer_class(nil), do: "border-base-300 bg-base-200 text-base-content/60"
  defp answer_class(200), do: "border-success/40 bg-success/10 text-success"

  defp answer_class(status) when status >= 500,
    do: "border-error/40 bg-error/10 text-error"

  defp answer_class(_status), do: "border-warning/40 bg-warning/10 text-warning"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      chats={@chat_list}
      active_chats={@active_chats}
      new_project={@new_project}
      voice={@voice}
    >
      <div class="h-full overflow-y-auto">
        <div class="mx-auto max-w-4xl px-4 py-10 sm:px-6">
          <div class="flex flex-wrap items-end justify-between gap-4">
            <div>
              <h1 class="text-2xl font-semibold tracking-tight">Operator log</h1>
              <p class="mt-1 text-sm text-base-content/60">
                Every request the Elia API's route handled and the answer it got,
                newest first. A command given below is a request like any other.
              </p>
            </div>

            <span
              id="operator-count"
              class="rounded-full border border-base-300 px-3 py-1 text-sm"
            >
              {@count} {if @count == 1, do: "entry", else: "entries"}
            </span>
          </div>

          <form
            id="operator-form"
            phx-submit="send"
            phx-change="draft"
            class="mt-8 flex flex-col gap-3"
          >
            <textarea
              id="operator-text"
              name="text"
              rows="3"
              placeholder="Tell the operator what to do — e.g. start a chat about the release notes"
              class="w-full rounded-xl border border-base-300 bg-base-100 px-3 py-2 text-sm"
            >{@text}</textarea>
            <div class="flex flex-wrap items-center gap-3">
              <button
                type="submit"
                id="operator-send"
                class="flex h-10 items-center gap-1.5 rounded-xl bg-base-content px-4 text-sm font-medium text-base-100 transition hover:opacity-90"
              >
                <.icon name="hero-paper-airplane" class="size-4" /> Send
              </button>
              <button
                type="button"
                id="operator-clear"
                phx-click="clear"
                class="flex h-10 items-center gap-1.5 rounded-xl border border-base-300 px-4 text-sm transition hover:bg-base-200"
              >
                <.icon name="hero-trash" class="size-4" /> Clear
              </button>
            </div>
            <p
              :if={@notice}
              id="operator-notice"
              class="rounded-lg bg-error/10 px-3 py-2 text-xs text-error"
            >
              {@notice}
            </p>
          </form>

          <p
            :if={@entries == []}
            id="operator-empty"
            class="mt-8 text-sm text-base-content/50"
          >
            No request has reached the operator yet. A command given above is the
            first one.
          </p>

          <ul id="operator-entries" class="mt-8 flex flex-col gap-3">
            <li
              :for={entry <- @entries}
              id={"operator-entry-#{entry.id}"}
              class="rounded-xl border border-base-300 p-3"
            >
              <div class="flex flex-wrap items-center gap-2 text-xs text-base-content/50">
                <span class="font-mono">{at(entry.at)} UTC</span>
                <span class="rounded-full border border-base-300 px-2 py-0.5">
                  {source_label(entry.source)}
                </span>
                <span class={[
                  "rounded-full border px-2 py-0.5 font-mono",
                  answer_class(entry.status)
                ]}>
                  {answer_label(entry.status)}
                </span>
              </div>

              <p class="mt-2 whitespace-pre-wrap break-words text-sm">
                {if entry.text == "", do: "—", else: entry.text}
              </p>

              <p
                :if={entry.reply}
                class="mt-2 whitespace-pre-wrap break-words rounded-lg bg-base-200 px-3 py-2 text-sm"
              >
                {entry.reply}
              </p>
            </li>
          </ul>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
