defmodule EliaWeb.ChatLive do
  use EliaWeb, :live_view

  alias Elia.{Agent, Snapshot}
  alias Elia.LLM
  alias Elia.LLM.{Compaction, Context, Images, Message}
  alias EliaWeb.{ChatList, ChatStatus, FileLinks}

  # UPLOAD-2: what one message may carry. The browser refuses a file over either
  # bound and says which (UPLOAD-2); the server refuses one that breaks them too,
  # so a client that lies about a size is still held to them.
  @max_upload_files 10
  @max_upload_bytes 25 * 1024 * 1024

  # NET-32: the decisions a host request asks for, in the order of the card's
  # buttons; the first two are the answers that allow the host, for this chat and
  # for its project (NET-33), and the last allows nothing.
  @host_decisions ["Allow for chat", "Allow for project", "Deny"]

  @impl true
  # PROJ-26: `/p/<id>/new` starts a chat in that project; an unknown id goes home.
  def mount(%{"project_id" => project_id}, _session, %{assigns: %{live_action: :new}} = socket) do
    case Elia.Projects.get(project_id) do
      nil -> {:ok, push_navigate(socket, to: ~p"/")}
      project -> start_new_chat(socket, project)
    end
  end

  # UI-77: `/chats` — the chat list's entry point, where deleting the open chat
  # lands (UI-65) — resumes the most
  # recent chat *of the open project* (PROJ-28, PROJ-31), and only starts a chat
  # in that project (PROJ-8) when it has none to resume. The app's start URL and
  # the header logo open the dashboard instead (`/`, DASH-1), and the sidebar's
  # "New chat" (UI-31) goes to the open project, `/p/<id>/new` above.
  def mount(_params, _session, %{assigns: %{live_action: :new}} = socket),
    do: mount_chat_list(Elia.Projects.default(), socket)

  def mount(%{"id" => id}, _session, socket) do
    if Elia.Store.valid_id?(id),
      do: mount_chat(id, socket),
      else: {:ok, push_navigate(socket, to: ~p"/")}
  end

  # UI-77: `/chats` for the open project (PROJ-28) — it resumes that project's
  # most recent chat, or starts one in it when it has none (PROJ-8, PROJ-31).
  defp mount_chat_list(project, socket) do
    :ok = Elia.Projects.set_default(project.id)

    case Elia.Store.latest(where: Elia.Projects.chats_of(project)) do
      %{id: id} -> {:ok, push_navigate(socket, to: ~p"/c/#{id}")}
      nil -> start_new_chat(socket, project)
    end
  end

  # PROJ-11: starting a chat in a project makes it the default, and the session
  # carries the project so the chat belongs to it from its first message.
  defp start_new_chat(socket, project) do
    :ok = Elia.Projects.set_default(project.id)
    id = Agent.new_id()
    # STORE-22, UI-63: the chat is saved as it is started, so the sidebar lists
    # it (as "New chat") before its first message. A save that fails is not
    # fatal (SESS-13): the chat opens either way.
    _ = Elia.Store.save(id, [], project: project.id)
    {:ok, _pid} = Agent.ensure_started(id, project: project)
    {:ok, push_navigate(socket, to: ~p"/c/#{id}")}
  end

  defp mount_chat(id, socket) do
    {:ok, _pid} = Agent.ensure_started(id)

    if connected?(socket) do
      Agent.subscribe(id)
      Elia.Skills.subscribe()
      Process.send_after(self(), :tick_now, 60_000)
    end

    snapshot = Agent.snapshot(id)
    project = snapshot.project
    {skills, _errors} = Elia.Skills.for_project(project)

    socket =
      socket
      |> assign(
        session_id: id,
        project: project,
        # FLINK-1, FLINK-5: where this chat's file mentions resolve — the
        # workspace the chat works in (PROJ-12).
        links: FileLinks.context(project, id),
        status: snapshot.status,
        tool_status: snapshot.tool_status,
        # SESS-7, ISOL-17: the jail each call the user is deciding on will run
        # under, so a page connecting while one waits draws its prompt right.
        awaiting_jail: snapshot.awaiting_jail,
        last_usage: snapshot.last_usage,
        show_context: false,
        # SESS-7: the chat's per-chat settings are one field.
        context_window: LLM.context_window(snapshot.settings.model),
        # COMPACT-2: the full history, which the transcript always shows, and the
        # chat's compaction state, from which the request view is derived.
        messages: [],
        compaction: %Compaction{},
        context_elided: 0,
        draft: "",
        draft_reasoning: "",
        form: to_form(%{"text" => ""}, as: :chat),
        # TITLE-1: the chat's own title when it has one, else the derivation
        # from its first user message (STORE-7).
        page_title: chat_title(snapshot),
        # DONE-1, DONE-4: whether this chat is marked done, so its control is
        # right on first render (SESS-7).
        done: snapshot.done,
        # UI-57: the message of this chat's pause, when its turn is paused.
        pause: snapshot.pause,
        # UI-48, EAPI-17: this chat's own task metadata, when it is a task
        # chat's — a sub-task's, which is the one that names the chat that
        # started it. A chat the operator started is an ordinary chat of the
        # user's: the marker of EAPI-14 is a saved field of its own (STORE-56),
        # not task metadata, so no header is drawn for it.
        task: task(snapshot.task),
        parent_title: parent_title(snapshot.task),
        chats_open: false,
        # UI-97: the composer toolbar's chat menu, shut until it is asked for.
        menu_open: false,
        now: DateTime.utc_now(),
        # MSGAT-6: the transcript items that carry a stamp, by id, so the tick
        # can send one again when its relative text has moved on — a streamed
        # item is only re-rendered when it is sent again.
        timed_items: %{},
        selection: LLM.selection(snapshot.settings.model),
        # CSET-9: the chat page names the jail setting (ISOL-16) and whether
        # the host has one at all (ISOL-12, ISOL-20); the switch itself is on
        # the chat settings page (CSET-5).
        jail: snapshot.settings.jail,
        jail_available: Elia.Shell.jailed?(),
        skills: skills,
        # UI-60: the compact transcript, chosen in the browser (localStorage).
        compact_view: false,
        # UI-62: the current step of the turn, the one-line summary of it that
        # the compact view shows, and whether the one-second refresh runs.
        activity: nil,
        work_summary: nil,
        work_ticking: false
      )
      # UPLOAD-1 - UPLOAD-4: the composer's attach control and what the message
      # being written is carrying. One entry per file picked, each with its own
      # progress (UPLOAD-1); the count is per message (`:selected`), so the next
      # message starts empty (UPLOAD-2, UPLOAD-5). The pick itself starts the
      # upload (`auto_upload`): the picker's own form carries `phx-change` and
      # never a submit, so nothing else is there to start it (UPLOAD-1).
      |> allow_upload(:uploads,
        accept: :any,
        auto_upload: true,
        max_entries: @max_upload_files,
        max_entries_mode: :selected,
        max_file_size: @max_upload_bytes
      )
      # UPLOAD-9: why a file could not be written, which the composer says.
      |> assign(upload_error: nil)
      # UI-4, UI-72: this page's sidebar is on screen from the first render, so
      # the list is read here, before the transcript is drawn. This chat's own
      # record is gone by now: its session has just started and cleared it
      # (INTR-3).
      |> ChatList.refresh()
      |> stream(:models, [])
      |> derive_view(snapshot.messages, snapshot.compaction, snapshot.last_usage)
      |> load_messages(snapshot.messages)
      |> refresh_work_summary()
      |> start_work_ticker()
      # PUSH-14: this page's own visibility events, which say whether the chat
      # is in front of the user (PUSH-13).
      |> attach_hook(:push_visibility, :handle_event, &report_visibility/3)

    {:ok, socket}
  end

  # PUSH-14: the client reports whether this page is visible, when it mounts and
  # whenever that changes. A hidden page is not one in front of the user, so it
  # does not suppress a push for this chat (PUSH-13), and the entry goes when
  # this process does, since `Elia.Push.Viewers` monitors it.
  defp report_visibility("visibility", %{"visible" => visible}, socket)
       when is_boolean(visible) do
    Elia.Push.Viewers.set(socket.assigns.session_id, self(), visible)
    {:halt, socket}
  end

  defp report_visibility(_event, _params, socket), do: {:cont, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      chats={@chat_list}
      active_chats={@active_chats}
      new_project={@new_project}
      voice={@voice}
      chats_sidebar
    >
      <%!-- UI-78: this fills the shell (`main`, a flex column) and lets its own
      column and the message list shrink to nothing, so the composer stays at
      the bottom of the screen however long the transcript is. PUSH-14: the
      page also reports here whether it is visible, so no notification is sent
      for the chat in front of the user (PUSH-13). --%>
      <div id="chat-shell" phx-hook=".ChatVisibility" class="relative flex min-h-0 flex-1">
        <%!-- UI-36: backdrop for the small-screen chat drawer. FEED-1: a
        backdrop is not a control, so it does not press — shrinking it would
        show the page's edges through it. --%>
        <button
          :if={@chat_list.open}
          type="button"
          id="chats-backdrop"
          phx-click="toggle_chats"
          aria-label="Close chats"
          class="absolute inset-0 z-20 bg-black/40 lg:hidden"
          data-press="none"
        ></button>
        <aside
          id="sidebar"
          phx-window-keydown={@chat_list.open && "close_chats"}
          phx-key="Escape"
          class={[
            "flex-col border-r border-base-300 lg:relative lg:z-auto lg:flex lg:w-[var(--sidebar-width,16rem)] lg:max-w-none lg:shrink-0 lg:bg-base-200/30 lg:shadow-none",
            @chat_list.open &&
              "absolute inset-y-0 left-0 z-30 flex w-72 max-w-[85vw] bg-base-100 shadow-xl",
            !@chat_list.open && "hidden"
          ]}
        >
          <div
            id="sidebar-resize"
            phx-hook=".SidebarResize"
            role="separator"
            aria-orientation="vertical"
            aria-label="Resize sidebar"
            tabindex="0"
            title="Drag to resize, double-click to reset"
            class="absolute inset-y-0 -right-1 z-10 hidden w-2 cursor-col-resize touch-none transition-colors hover:bg-primary/30 focus-visible:bg-primary/30 focus-visible:outline-none active:bg-primary/40 lg:block"
          >
          </div>
          <%!-- UI-4, UI-5, UI-31 to UI-34, UI-36, UI-64, UI-84: the chat list
          itself, drawn from the list's shared state, so this page's sidebar and
          the drawer every other page opens cannot drift apart (UI-91, UI-92). --%>
          <ChatList.chat_list state={@chat_list} open_project={@project} />
        </aside>
        <div class="flex min-h-0 min-w-0 flex-1 flex-col">
          <.task_header
            :if={@task}
            task={@task}
            chat={%{id: @session_id, done: @done}}
            marks={@chat_list}
            parent_title={@parent_title}
          />
          <%!-- UI-96: the chat's title, above the context indicator (CTX-1). --%>
          <.title_header title={@page_title} worktree={Elia.Worktrees.exists?(@session_id)} />
          <.context_header
            total={@context_breakdown.total}
            context_length={@context_window.context_length}
            show={@show_context}
            buckets={@context_breakdown.buckets}
            provider_tokens={Context.provider_input_tokens(@last_usage)}
            cache_usage={Context.provider_cached_tokens(@last_usage)}
            elided={@context_elided}
          />
          <%!-- UI-57: the turn paused at a limit; the user decides. --%>
          <div
            :if={@pause}
            id="pause-banner"
            class="border-b border-warning/40 bg-warning/10"
          >
            <div class="mx-auto flex max-w-3xl flex-wrap items-center gap-2 px-4 py-2 text-sm sm:px-6">
              <.icon name="hero-pause-circle" class="size-4 shrink-0 text-warning" />
              <span id="pause-message" class="min-w-0 flex-1">{@pause}</span>
              <button
                type="button"
                id="fail-button"
                phx-click="fail_task"
                title="End the sub-task now"
                class="rounded-lg px-3 py-1 text-xs font-medium text-base-content/70 transition hover:bg-base-300"
              >
                Fail
              </button>
              <button
                type="button"
                id="resume-button"
                phx-click="resume"
                title="Continue with a fresh budget"
                class="rounded-lg bg-primary px-3 py-1 text-xs font-medium text-primary-content transition hover:brightness-110"
              >
                Continue
              </button>
            </div>
          </div>
          <div id="transcript-scroll" class="min-h-0 flex-1 overflow-y-auto" phx-hook=".ScrollBottom">
            <div class="mx-auto max-w-3xl space-y-5 px-4 py-8 sm:px-6">
              <div id="transcript" phx-update="stream" class="space-y-5">
                <div id="transcript-empty" class="hidden only:block py-24 text-center">
                  <p class="text-2xl font-semibold tracking-tight">What should we work on?</p>
                  <p class="mt-2 text-sm text-base-content/60">
                    Elia can run shell commands on this machine. You approve every command.
                  </p>
                </div>
                <div
                  :for={{dom_id, item} <- @streams.items}
                  id={dom_id}
                  class="group/item"
                  data-request-status={request_status(item)}
                >
                  <%!-- UI-56: an item the model was not sent is dimmed, so a pruned region reads at a glance. --%>
                  <div
                    class={["transition-opacity", pruned?(item) && "opacity-40 hover:opacity-100"]}
                    data-pruned={to_string(pruned?(item))}
                  >
                    <.item item={item} jail={@jail} links={@links} chats={@chat_list.chats} />
                  </div>
                  <%!-- MSGAT-5, MSGAT-7: when this item was added, in relative
                  form, under it — with the request annotation it may carry and,
                  for the message a fork is taken at, FORK-1's control. --%>
                  <div
                    :if={
                      Map.get(item, :at) || (!@compact_view && Map.get(item, :request_status)) ||
                        fork_index(item)
                    }
                    class={["mt-1 flex items-center gap-2", item.kind == :user && "justify-end"]}
                  >
                    <.item_time id={"at-#{item.id}"} at={Map.get(item, :at)} now={@now} />
                    <.item_meta :if={!@compact_view and Map.get(item, :request_status)} item={item} />
                    <.fork_button
                      :if={fork_index(item)}
                      id={"fork-#{item.id}"}
                      index={fork_index(item)}
                    />
                  </div>
                </div>
              </div>

              <div :if={@draft_reasoning != "" and !@compact_view} id="draft-reasoning">
                <.item item={%{kind: :reasoning, text: @draft_reasoning, streaming: true}} />
              </div>
              <div :if={@draft != ""} id="draft">
                <.item item={%{kind: :assistant, text: @draft}} links={@links} />
              </div>
              <%!-- UI-62: the compact view's one-line summary of the current step. --%>
              <div
                :if={@compact_view and @work_summary}
                id="work-summary"
                class="flex flex-wrap items-center gap-2 text-sm text-base-content/60"
              >
                <.icon name="hero-arrow-path" class="size-3.5 shrink-0 motion-safe:animate-spin" />
                <span>{@work_summary}</span>
                <button
                  :if={@status in [:awaiting_approval, :awaiting_input]}
                  type="button"
                  id="work-summary-review"
                  phx-click="set_compact_view"
                  phx-value-on="false"
                  title={
                    if @status == :awaiting_approval,
                      do: "Show the tool call so you can approve it",
                      else: "Show the question so you can answer it"
                  }
                  class="rounded-lg border border-warning/50 px-2 py-0.5 text-xs font-medium text-warning transition hover:bg-warning/10 active:scale-95"
                >
                  Review
                </button>
              </div>
              <div
                :if={!@compact_view and @status == :running and @draft == ""}
                id="thinking-indicator"
                class="flex items-center gap-2 text-sm text-base-content/50"
              >
                <span class="flex gap-1">
                  <span class="size-1.5 animate-bounce rounded-full bg-current [animation-delay:-0.3s]" />
                  <span class="size-1.5 animate-bounce rounded-full bg-current [animation-delay:-0.15s]" />
                  <span class="size-1.5 animate-bounce rounded-full bg-current" />
                </span>
                Working
              </div>
            </div>
          </div>

          <div class="border-t border-base-300 bg-base-100">
            <div class="mx-auto flex max-w-3xl flex-wrap items-center gap-2 px-4 pt-3 sm:px-6">
              <%!-- UI-97: this chat's own controls behind one trigger — the model
              in use, its settings page (model, auto-approval, jail, limits,
              context), its terminal and its done control — in a panel that
              opens upward, since this bar sits at the bottom of the screen. --%>
              <div
                class="relative"
                phx-click-away="close_menu"
                phx-window-keydown="close_menu"
                phx-key="Escape"
              >
                <button
                  type="button"
                  id="chat-menu-button"
                  phx-click="toggle_menu"
                  aria-haspopup="true"
                  aria-expanded={to_string(@menu_open)}
                  title="This chat: its model, settings, terminal and done"
                  class={[
                    "grid size-11 shrink-0 place-items-center rounded-xl border transition",
                    @menu_open && "border-primary/50 bg-primary/5 text-primary",
                    !@menu_open &&
                      "border-base-300 text-base-content/70 hover:border-base-content/20 hover:text-base-content"
                  ]}
                >
                  <.icon name="hero-ellipsis-horizontal" class="size-5" />
                </button>

                <div
                  :if={@menu_open}
                  id="chat-menu"
                  class="absolute bottom-full left-0 z-30 mb-2 w-[min(20rem,calc(100vw-2rem))] overflow-hidden rounded-xl border border-base-300 bg-base-100 shadow-xl shadow-base-content/5 motion-safe:animate-[picker-in_120ms_ease-out]"
                >
                  <%!-- CSET-8: the model in use, so what is answering is readable
                  while the menu is open — as text, not as a control. --%>
                  <div class="flex max-w-full items-center gap-1.5 border-b border-base-300 px-3 py-2 text-xs text-base-content/70">
                    <.provider_badge provider={@selection.provider} size="xs" />
                    <span id="chat-settings-model" class="truncate font-medium">
                      {@selection.name}
                    </span>
                  </div>
                  <div class="flex flex-col gap-0.5 p-1">
                    <%!-- CSET-8: the chat's own settings live on their own page;
                    this is the way there. --%>
                    <.link
                      navigate={~p"/c/#{@session_id}/settings"}
                      id="chat-settings-link"
                      title="This chat's model, auto-approval, jail, limits and context"
                      class="flex items-center gap-2 rounded-lg px-3 py-2.5 text-sm text-base-content/80 transition hover:bg-base-200 hover:text-base-content"
                    >
                      <.icon name="hero-cog-6-tooth" class="size-4 shrink-0 opacity-70" />
                      <span class="font-medium">Chat settings</span>
                    </.link>
                    <%!-- TERM-19: this chat's terminal, where a shell or a
                    terminal app runs. --%>
                    <.link
                      navigate={~p"/c/#{@session_id}/terminal"}
                      id="chat-terminal-link"
                      title="Run a terminal app in this chat's workspace"
                      class="flex items-center gap-2 rounded-lg px-3 py-2.5 text-sm text-base-content/80 transition hover:bg-base-200 hover:text-base-content"
                    >
                      <.icon name="hero-command-line" class="size-4 shrink-0 opacity-70" />
                      <span class="font-medium">Terminal</span>
                    </.link>
                    <%!-- DONE-4, UI-79: mark this chat done, or reopen it. On a
                    task chat the same control is what ends the task (DONE-3). --%>
                    <button
                      type="button"
                      id="done-toggle"
                      phx-click="toggle_done"
                      aria-pressed={to_string(@done)}
                      title={
                        if @done,
                          do: "Reopen this chat: a message continues it as before",
                          else: "Mark this chat done: its work has landed and it needs nothing more"
                      }
                      class={[
                        "flex items-center gap-2 rounded-lg px-3 py-2.5 text-left text-sm transition hover:bg-base-200",
                        @done && "text-success",
                        !@done && "text-base-content/80 hover:text-base-content"
                      ]}
                    >
                      <.icon name="hero-check-circle" class="size-4 shrink-0 opacity-70" />
                      <span class="font-medium">{if @done, do: "Reopen", else: "Mark done"}</span>
                    </button>
                  </div>
                </div>
              </div>
              <%!-- CSET-9, ISOL-17: the jail belongs where commands run, and in
              sight — a warning inside a shut menu is not a warning. --%>
              <span
                :if={!@jail_available}
                id="jail-unavailable"
                class="text-xs text-base-content/50"
              >
                This host has no jail, so commands run unjailed.
              </span>
              <span :if={@jail_available and !@jail} id="jail-warning" class="text-xs text-warning">
                Not jailed: commands can read the settings database and your credentials.
              </span>
              <%!-- UI-60, CSET-10: switch the transcript between full and
              compact; it acts on what is being read, so it stays in the bar. --%>
              <button
                type="button"
                id="view-toggle"
                phx-click="toggle_view"
                phx-hook=".ViewToggle"
                aria-pressed={to_string(@compact_view)}
                title={
                  if @compact_view,
                    do: "Show tool calls and reasoning",
                    else: "Hide tool calls and reasoning, keeping only the messages"
                }
                class={[
                  "group flex h-11 shrink-0 items-center gap-1.5 rounded-xl border px-3.5 text-sm transition",
                  @compact_view && "border-primary/50 bg-primary/5 text-primary",
                  !@compact_view &&
                    "border-base-300 text-base-content/70 hover:border-base-content/20 hover:text-base-content"
                ]}
              >
                <.icon name="hero-bars-3-bottom-left" class="size-5 shrink-0 opacity-70" />
                <span class="font-medium">Focus</span>
              </button>
            </div>
            <%!-- UPLOAD-1: the attach control, a label around the picker so one
            press opens it. The picker sits in its own form, a sibling of the
            message box's — never inside it, since a form cannot hold another —
            so that picking a file reports a change to this form alone: the text
            being written stays in the browser until it is sent (UI-89). --%>
            <div class="mx-auto max-w-3xl px-4 pt-2 pb-4 sm:px-6">
              <%!-- UPLOAD-1, UPLOAD-2, UPLOAD-3: a chip for every file the
              composer holds — the name the browser gave it and its size in
              bytes, how far it is (UPLOAD-1) or, for a file over a bound, why
              it was not taken (UPLOAD-2) — and the button that drops it. --%>
              <div
                :if={entries(@uploads.uploads) != []}
                id="upload-list"
                class="mb-2 flex flex-wrap items-center gap-2"
              >
                <div
                  :for={entry <- entries(@uploads.uploads)}
                  id={"upload-#{entry.ref}"}
                  class="flex items-center gap-2 rounded-xl border border-base-300 bg-base-200/60 py-1 pr-1 pl-2.5 text-xs"
                >
                  <.icon name="hero-document" class="size-3.5 shrink-0 opacity-70" />
                  <span class="max-w-40 truncate font-medium">{entry.client_name}</span>
                  <span class="text-base-content/50">{entry.client_size} B</span>
                  <span :if={!entry.valid?} class="text-error">
                    {refused_text(@uploads.uploads, entry)}
                  </span>
                  <span
                    :if={entry.valid? and !entry.done?}
                    id={"upload-progress-#{entry.ref}"}
                    class="text-base-content/50"
                  >
                    {entry.progress}%
                  </span>
                  <button
                    :if={@status == :idle}
                    type="button"
                    id={"upload-remove-#{entry.ref}"}
                    phx-click="remove_upload"
                    phx-value-ref={entry.ref}
                    title="Remove this file"
                    aria-label={"Remove #{entry.client_name}"}
                    class="grid size-5 place-items-center rounded-full text-base-content/50 transition hover:bg-base-content/10 hover:text-base-content"
                  >
                    <.icon name="hero-x-mark" class="size-3.5" />
                  </button>
                </div>
              </div>
              <%!-- UPLOAD-2, UPLOAD-9, UPLOAD-15: what a send has to say. --%>
              <p
                :if={upload_error(@uploads.uploads, @upload_error)}
                id="upload-error"
                class="mb-2 text-xs text-error"
              >
                {upload_error(@uploads.uploads, @upload_error)}
              </p>
              <div class="flex items-end gap-2">
                <%!-- UPLOAD-4: not there at all while a turn runs, when no file
                can be picked. --%>
                <form
                  :if={@status == :idle}
                  id="upload-form"
                  phx-change="validate_uploads"
                  class="shrink-0"
                >
                  <label
                    id="upload-button"
                    role="button"
                    title="Attach files"
                    class="grid size-11 cursor-pointer place-items-center rounded-xl border border-base-300 text-base-content/70 transition hover:border-base-content/20 hover:text-base-content"
                  >
                    <.icon name="hero-paper-clip" class="size-5" />
                    <span class="sr-only">Attach files</span>
                    <.live_file_input upload={@uploads.uploads} class="sr-only" />
                  </label>
                </form>
                <.form
                  for={@form}
                  id="chat-form"
                  phx-submit="send"
                  class="flex min-w-0 flex-1 items-end gap-2"
                >
                  <textarea
                    id="chat-input"
                    name={@form[:text].name}
                    rows="1"
                    phx-hook=".SubmitOnEnter"
                    data-draft-key={"elia:draft:#{@session_id}"}
                    placeholder={if @status == :idle, do: "Message Elia…", else: "Elia is working…"}
                    disabled={@status != :idle}
                    class="max-h-48 min-h-11 flex-1 resize-none rounded-xl border border-base-300 bg-base-200/50 px-4 py-2.5 text-sm outline-none transition focus:border-primary focus:bg-base-100 disabled:opacity-60"
                  >{@form[:text].value}</textarea>
                  <button
                    :if={@status == :idle}
                    type="submit"
                    id="send-button"
                    class="grid size-11 shrink-0 place-items-center rounded-xl bg-primary text-primary-content transition hover:brightness-110"
                  >
                    <.icon name="hero-arrow-up" class="size-5" />
                  </button>
                  <button
                    :if={@status != :idle}
                    type="button"
                    id="stop-button"
                    phx-click="stop"
                    class="grid size-11 shrink-0 place-items-center rounded-xl bg-base-300 transition hover:bg-error hover:text-error-content"
                    title="Stop"
                  >
                    <.icon name="hero-stop-solid" class="size-5" />
                  </button>
                </.form>
              </div>
            </div>
          </div>
        </div>
        <%!-- CITE-7 - CITE-12: the requirement's text a citation is shown for —
        while the pointer rests on it, and on a tap, which is what a touch screen
        has instead of a hover. The server renders it empty and hidden, `.SpecTip`
        fills it with the citation's own markup (CITE-3, CITE-9) and places it,
        and LiveView never patches it, exactly as the image viewer below. Its
        closed state and its look are its own markup (`style`), never a rule in
        assets/css: a page can render this markup while it still holds the
        stylesheet from before the change (HOT-8, IMG-7), and a rule that page
        never loaded is no rule at all.

        CITE-8, CITE-12: it takes no tap — a tap in its place reaches what is
        behind it, which is what `pointer-events: none` here does — while its own
        links do take the pointer, which each of them says for itself
        (`EliaWeb.SpecRefs`), so a link in it can be clicked and the tooltip's
        text can be reached through. --%>
        <div
          id="spec-tip"
          phx-hook=".SpecTip"
          phx-update="ignore"
          role="tooltip"
          style="display: none; position: fixed; z-index: 60; max-width: min(22rem, calc(100vw - 1.5rem)); padding: 0.5rem 0.75rem; border: 1px solid var(--color-base-300, #d4d4d8); border-radius: 0.5rem; background-color: var(--color-base-100, #fff); color: var(--color-base-content, #18181b); font-size: 0.75rem; line-height: 1.5; overflow-wrap: anywhere; pointer-events: none; box-shadow: 0 10px 25px rgb(0 0 0 / 0.18)"
        >
        </div>
        <%!-- IMG-1 - IMG-8: an image in the transcript opens here, over the chat
        (specs/image-viewer.md), so a click never leaves the page and the back
        button closes the viewer rather than the app. The server renders it
        hidden, outside the transcript's stream; `.ZoomImage` shows it, fills in
        the picture and keeps the history entry (IMG-4). Its hidden state and its
        backdrop are its own markup's, never a rule in assets/css (IMG-7): a
        reload reaches an open page as markup while it keeps the stylesheet it
        loaded (HOT-8), and an overlay as wide as the page that only a *new* rule
        keeps hidden would swallow every tap of such a page. LiveView never
        patches it either (IMG-7): it is the client's, whose own `style` says
        whether it is open (IMG-8). --%>
        <div
          id="image-lightbox"
          phx-hook=".ZoomImage"
          phx-update="ignore"
          role="dialog"
          aria-modal="true"
          aria-label="Image"
          style="display: none; background-color: rgb(0 0 0 / 0.85)"
          class="fixed inset-0 z-50 flex-col items-center justify-center gap-3 p-4 touch-pinch-zoom"
        >
          <button
            type="button"
            id="image-lightbox-close"
            title="Close (Esc)"
            aria-label="Close image"
            class="absolute top-3 right-3 grid size-11 place-items-center rounded-full bg-base-100/90 text-base-content shadow-lg transition hover:bg-base-100"
          >
            <.icon name="hero-x-mark" class="size-6" />
          </button>
          <img
            id="image-lightbox-image"
            alt=""
            class="max-h-full max-w-full rounded-lg border border-base-300 bg-base-100 object-contain shadow-2xl"
          />
        </div>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".SubmitOnEnter">
        // The composer's box: Enter sends, it grows with its content, it clears
        // when the message was sent, and — UI-89 — what is typed in it outlives
        // the page. The draft is the browser's own, keyed by the chat
        // (`data-draft-key`), so a chat reopened later, in this tab or another,
        // finds its half-written message where it was left, and nothing of it
        // reaches the server or the saved chat. FORK-3: a fork taken at a user
        // message puts that message's text in the fork's box the same way — the
        // server hands it over as the fork's own draft, before the page follows
        // the navigation to it, so the box is the one that reads it.
        export default {
          mounted() {
            const resize = () => {
              this.el.style.height = "auto"
              this.el.style.height = this.el.scrollHeight + "px"
            }
            this.resize = resize

            this.el.addEventListener("input", () => {
              resize()
              this.save()
            })
            this.el.addEventListener("keydown", e => {
              if (e.key === "Enter" && !e.shiftKey && !e.isComposing) {
                e.preventDefault()
                this.el.form.requestSubmit()
              }
            })
            // FORK-3, UI-89: a fork's message text arrives with the
            // navigation to the fork, so it is written under the key that
            // chat's box reads before this page goes.
            this.handleEvent("chat:fork", ({id, draft}) => {
              if (!id || !draft) return
              try {
                localStorage.setItem(`elia:draft:${id}`, draft)
              } catch (_e) {}
            })

            // UI-23: the message went, so the draft goes with it.
            this.handleEvent("chat:clear", () => {
              this.el.value = ""
              this.drop()
              resize()
            })

            // UI-89: a LiveView patch can hand this element another chat's key
            // (a live redirect reuses the page's DOM), so what is written down
            // follows the chat the box now belongs to.
            this.key = this.el.dataset.draftKey
            this.restore()
          },
          updated() {
            if (this.key !== this.el.dataset.draftKey) {
              this.key = this.el.dataset.draftKey
              this.restore()
            }
            if (!this.el.disabled) this.el.focus()
          },
          // UI-89: the box on its way out keeps what is in it, for a page that
          // was closed rather than navigated away from.
          destroyed() {
            this.save()
          },
          restore() {
            if (!this.key) return
            this.el.value = this.stored() || ""
            this.resize()
          },
          save() {
            if (!this.key) return
            try {
              if (this.el.value === "") localStorage.removeItem(this.key)
              else localStorage.setItem(this.key, this.el.value)
            } catch (_e) {}
          },
          drop() {
            if (!this.key) return
            try {
              localStorage.removeItem(this.key)
            } catch (_e) {}
          },
          stored() {
            try {
              return localStorage.getItem(this.key)
            } catch (_e) {
              return null
            }
          }
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ChatVisibility">
        // PUSH-14, PUSH-24: report whether this page is in front of the user, so
        // that no notification arrives for the chat being read (PUSH-13). It is
        // reported on the events that change it — another tab, a backgrounded
        // app or a locked screen (visibilitychange), another window (focus,
        // blur) and the page being put away (pagehide) — and not on a heartbeat.
        // A page that goes away needs nothing of its own: LiveView disconnects
        // the socket as it is put away, and this process going is what forgets
        // it (PUSH-14).
        export default {
          mounted() {
            this.focused = document.hasFocus()
            this.report = () =>
              this.pushEvent("visibility", {visible: this.focused && this.visible()})

            this.onVisibility = () => this.report()
            this.onFocus = () => {
              this.focused = true
              this.report()
            }
            this.onBlur = () => {
              this.focused = false
              this.report()
            }
            this.onHide = () => {
              this.focused = false
              this.report()
            }

            this.report()

            document.addEventListener("visibilitychange", this.onVisibility)
            window.addEventListener("focus", this.onFocus)
            window.addEventListener("blur", this.onBlur)
            window.addEventListener("pagehide", this.onHide)
          },

          visible() {
            return document.visibilityState === "visible"
          },

          destroyed() {
            document.removeEventListener("visibilitychange", this.onVisibility)
            window.removeEventListener("focus", this.onFocus)
            window.removeEventListener("blur", this.onBlur)
            window.removeEventListener("pagehide", this.onHide)
          }
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".SidebarResize">
        // The width lives in a CSS variable on <html>, so LiveView patches
        // (which rewrite element attributes) never reset it.
        const KEY = "elia:sidebar-width"
        const DEFAULT = 256
        const MIN = 192
        const MAX = 640

        export default {
          mounted() {
            const root = document.documentElement
            const aside = this.el.parentElement
            const clamp = w => Math.round(Math.min(Math.max(w, MIN), MAX, window.innerWidth / 2))
            const current = () => aside.getBoundingClientRect().width
            const apply = w => {
              root.style.setProperty("--sidebar-width", clamp(w) + "px")
              this.el.setAttribute("aria-valuenow", clamp(w))
            }
            const save = () => {
              try { localStorage.setItem(KEY, String(Math.round(current()))) } catch (_e) {}
            }

            this.el.setAttribute("aria-valuemin", MIN)
            this.el.setAttribute("aria-valuemax", MAX)

            let stored = null
            try { stored = parseInt(localStorage.getItem(KEY), 10) } catch (_e) {}
            if (stored) apply(stored)
            else this.el.setAttribute("aria-valuenow", DEFAULT)

            this.el.addEventListener("pointerdown", e => {
              e.preventDefault()
              this.el.setPointerCapture(e.pointerId)
              this.dragging = {x: e.clientX, width: current()}
              document.body.style.userSelect = "none"
            })
            this.el.addEventListener("pointermove", e => {
              if (this.dragging) apply(this.dragging.width + e.clientX - this.dragging.x)
            })
            const stop = () => {
              if (!this.dragging) return
              this.dragging = null
              document.body.style.userSelect = ""
              save()
            }
            this.el.addEventListener("pointerup", stop)
            this.el.addEventListener("pointercancel", stop)

            this.el.addEventListener("dblclick", () => {
              apply(DEFAULT)
              try { localStorage.removeItem(KEY) } catch (_e) {}
            })

            this.el.addEventListener("keydown", e => {
              const step = e.shiftKey ? 48 : 16
              if (e.key === "ArrowLeft") apply(current() - step)
              else if (e.key === "ArrowRight") apply(current() + step)
              else return
              e.preventDefault()
              save()
            })
          }
        }
      </script>
      <%!-- UI-14, UI-95: the transcript follows its end as content arrives, until
      the reader moves it up themselves. Their move is taken from the input event
      itself — a wheel up, a finger on the transcript, an upward key, a press on
      its scrollbar — and not from the `scroll` event, which a browser fires a
      frame later: content still arriving in that frame would otherwise pull the
      view back to the end before the reader's move was ever seen. Their move
      turns the following off for good — coming back to the end is what starts it
      again — so the tolerance below covers only displacement they did not cause:
      read as the position alone, it undid a move of theirs that left them within
      it, which is what made a scroll up while output streamed come down to
      jumping more than the tolerance at a time. --%>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ScrollBottom">
        const UP_KEYS = ["ArrowUp", "PageUp", "Home"]

        // UI-14: how far from the end content arriving still counts as the end —
        // displacement the reader did not cause, which does not stop the
        // following — and how close to it counts as their having come back.
        const DRIFT_TOLERANCE = 80
        const END_TOLERANCE = 8

        export default {
          mounted() {
            this.stick = true

            const gap = () => this.el.scrollHeight - this.el.scrollTop - this.el.clientHeight
            const atEnd = () => gap() < DRIFT_TOLERANCE
            const backAtEnd = () => gap() < END_TOLERANCE

            // UI-14: the following is off once the reader has moved up, and only
            // their being at the end again starts it — so a move of theirs is
            // never undone by the position drifting back inside the tolerance
            // content arriving is allowed (DRIFT_TOLERANCE), and displacement
            // that is no move of theirs still is not counted as one.
            this.el.addEventListener("scroll", () => {
              this.stick = this.stick ? atEnd() : backAtEnd()
            })

            // UI-87: the jump-to-the-end button (phx-click's JS.dispatch) asks
            // for the end, and the follow state comes back with it, so content
            // arriving afterwards is followed again (UI-14).
            this.el.addEventListener("elia:scroll-bottom", () => {
              this.stick = true
              this.el.scrollTop = this.el.scrollHeight
            })

            // UI-95: the reader moving up, heard when they do it rather than
            // when the browser reports the position afterwards.
            this.el.addEventListener(
              "wheel",
              e => {
                if (e.deltaY < 0) this.stick = false
              },
              {passive: true}
            )

            this.el.addEventListener("keydown", e => {
              if (UP_KEYS.includes(e.key)) this.stick = false
            })

            // A finger on the transcript is the reader taking its position: a
            // drag up it, or a tap that moves nothing, which lets go at the end
            // and so leaves the following on (UI-14).
            this.el.addEventListener("touchstart", () => (this.stick = false), {passive: true})
            this.el.addEventListener("touchend", () => (this.stick = backAtEnd()), {
              passive: true
            })

            // The scrollbar is the element: a press inside the transcript is on a
            // message, a link or a button. Dragging the bar is a move up by hand,
            // which no `wheel` reaches; letting go of it, at the end or not, is
            // where the reader left it (UI-14).
            this.el.addEventListener("mousedown", e => {
              if (e.target === this.el) this.stick = false
            })

            this.el.addEventListener("mouseup", e => {
              if (e.target === this.el) this.stick = backAtEnd()
            })

            new MutationObserver(() => {
              if (this.stick) this.el.scrollTop = this.el.scrollHeight
            }).observe(this.el, {childList: true, subtree: true, characterData: true})

            this.el.scrollTop = this.el.scrollHeight
          }
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ViewToggle">
        // UI-60: the compact view is remembered per browser, so every chat
        // opens the way the reader last left it.
        const KEY = "elia:compact-view"

        export default {
          mounted() {
            let stored = null
            try { stored = localStorage.getItem(KEY) } catch (_e) {}
            if (stored === "1") this.pushEvent("set_compact_view", {on: true})
            this.handleEvent("view:remember", ({on}) => {
              try { localStorage.setItem(KEY, on ? "1" : "0") } catch (_e) {}
            })
          }
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ZoomImage">
        // PREVIEW-8, IMG-1 - IMG-8 (specs/image-viewer.md): an image in the
        // transcript — a preview's screenshot, for instance — is shown at the
        // transcript's width, which can be too small to read, so a click opens
        // it in this viewer, over the chat. Never a new tab: that leaves the
        // page, and in an installed app it leaves the back button nothing to go
        // back to, so Android's closes the whole app.
        export default {
          mounted() {
            this.viewer = this.el.querySelector("#image-lightbox-image")
            this.closeButton = this.el.querySelector("#image-lightbox-close")

            // IMG-6: a delegated listener (rather than wrapping the images)
            // leaves the transcript's markup alone, so DOM patching never
            // fights it. It takes an image wherever the transcript put it — in
            // Markdown, a saved message or a streaming draft, which is outside
            // the transcript's own stream, and the picture a card looked at
            // (VISION-16) — and leaves an image inside a link to its link
            // (IMG-1).
            this.onClick = event => {
              const img = event.target instanceof HTMLImageElement ? event.target : null
              if (!img || !img.closest(".markdown, [data-transcript-image]") || img.closest("a")) return
              this.open(img)
            }
            document.addEventListener("click", this.onClick)

            // IMG-3: the backdrop closes it — never the picture itself — and so
            // does the viewer's own close button.
            this.el.addEventListener("click", event => {
              if (event.target === this.el) this.close()
            })
            this.closeButton.addEventListener("click", () => this.close())

            this.onKey = event => {
              if (event.key === "Escape") this.close()
            }
            window.addEventListener("keydown", this.onKey)

            // IMG-3: a page navigation takes the viewer away with it, without
            // touching the history the navigation itself has just changed.
            this.onNavigate = () => this.close({left: true})
            window.addEventListener("phx:navigate", this.onNavigate)

            // IMG-4: the back button — Android's in an installed app included —
            // closes the viewer rather than leaving the chat.
            this.onPop = () => this.close({left: true})
            window.addEventListener("popstate", this.onPop)
          },

          destroyed() {
            document.removeEventListener("click", this.onClick)
            window.removeEventListener("keydown", this.onKey)
            window.removeEventListener("phx:navigate", this.onNavigate)
            window.removeEventListener("popstate", this.onPop)
          },

          // IMG-8: whether the viewer is open is the DOM's own state — the
          // element's inline style, which the server renders closed — never
          // this instance's memory, so a hook that has just mounted closes a
          // viewer an earlier instance opened (see `close` below).
          isOpen() {
            return this.el.style.display !== "none"
          },

          // IMG-2: the picture, scaled to fit the viewport. IMG-5: focus goes to
          // the close button, so Escape and Enter work without a tap.
          open(img) {
            if (this.isOpen()) return

            // The URL the Markdown wrote, not the absolute one the DOM reports,
            // so it stays right behind a proxy that prefixes the app's paths.
            this.viewer.src = img.getAttribute("src") || img.src
            this.viewer.alt = img.alt || ""
            this.el.setAttribute("aria-label", img.alt || "Image")
            this.el.style.display = "flex"
            this.closeButton.focus()

            // IMG-4: one entry, the URL unchanged, so the back button closes
            // the viewer instead of leaving the chat.
            history.pushState({eliaImageViewer: true}, "", window.location.href)
          },

          // The DOM says whether it is open, so this is the same answer in a hook
          // whose own opening it never saw (IMG-8). `left` is for the ways that
          // already moved the history — the back button, a navigation — which
          // must not be moved again here (IMG-4).
          close({left = false} = {}) {
            if (!this.isOpen()) return

            this.el.style.display = "none"
            this.viewer.removeAttribute("src")
            this.viewer.alt = ""
            if (!left) history.back()
          }
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".SpecTip">
        // CITE-7 - CITE-13 (specs/spec-citations.md): a citation
        // (`span.spec-cite`) in an assistant message — the saved transcript or
        // the streaming draft — shows the requirement's own text in the popover
        // #spec-tip beside it: while the pointer rests on the citation, and on a
        // tap, which is what a touch screen has instead of a hover. It is the
        // app's own rather than the browser's `title` because it carries links
        // (CITE-10, CITE-11): to the requirement's own file and line, and to
        // every requirement its statement names. A delegated listener leaves the
        // message's markup alone, so LiveView's patching never fights it — as
        // the image viewer's does (IMG-1, IMG-6).
        //
        // CITE-3, CITE-9: the tooltip's markup is the server's own, built and
        // escaped there (`EliaWeb.SpecRefs`), and travels on the citation as
        // `data-tip`. It goes into the popover as `innerHTML` — the one place
        // markup from the page is taken as markup, which is safe because the
        // server wrote it and escaped everything in it but its own links.
        export default {
          mounted() {
            // CITE-8: the citation the popover is showing, or null when it is
            // closed. The DOM says whether it is open (its own `display`), so
            // this is only the anchor to compare against.
            this.anchor = null

            // CITE-7, CITE-12: the gap `place` leaves between the tooltip and
            // its citation, which is also the pointer's way from one to the
            // other.
            this.gap = 8

            // CITE-8: whether the pointer last went down as a finger. A tap
            // arrives as a `click` — the browser sends one after `touchend` —
            // and a tap is the one press that toggles; see `onPress`.
            this.touch = false

            // CITE-13: the browser's own tooltip must not show beside the app's,
            // so no citation keeps its `title` while this hook runs. A page whose
            // bundle never loaded keeps it, and it is the text such a page shows
            // (CITE-2, CITE-3).
            this.stripTitles()

            // CITE-7, CITE-12: the pointer resting on a citation shows the text a
            // tap shows. A touch pointer has no hover of its own — its
            // `pointerover` would open the popover and the `click` that follows
            // in the same tap would close it again, which is the bug the popover
            // exists to fix — so hovering is the mouse's and the pen's.
            this.onOver = event => {
              if (event.pointerType === "touch") return

              const target = event.target instanceof Element ? event.target : null
              if (!target) return

              const cite = target.closest(".spec-cite")
              if (cite) return this.open(cite)

              // CITE-12: a pointer over the tooltip itself, or on its way into
              // it from the citation, is no reason to close it.
              if (target.closest("#spec-tip") || this.nearTheTip(event)) return

              this.close()
            }
            document.addEventListener("pointerover", this.onOver)

            // CITE-8: the pointer leaving the citation and the tooltip closes
            // it, the pointer's own way from one to the other excepted, which is
            // CITE-12. A finger never leaves: a touch screen closes the tooltip
            // with a second tap, or with a tap anywhere else.
            this.onOut = event => {
              if (event.pointerType === "touch") return
              if (!this.anchor) return

              const target = event.target instanceof Element ? event.target : null
              const to = event.relatedTarget instanceof Element ? event.relatedTarget : null
              if (!target) return

              if (to && (this.el.contains(to) || to.closest(".spec-cite"))) return
              if (this.nearTheTip(event)) return

              this.close()
            }
            document.addEventListener("pointerout", this.onOut)

            // CITE-8: a tap on a citation already showing its text closes it,
            // and a tap or a click anywhere else closes it too. A click with the
            // pointer resting on the citation is not that tap: what is on screen
            // came from the pointer alone (CITE-7), and a click leaves it there.
            this.onPress = event => {
              const target = event.target instanceof Element ? event.target : null
              const cite = target && target.closest(".spec-cite")
              if (!cite) return this.close()
              if (cite === this.anchor && this.touch) return this.close()

              this.open(cite)
            }
            document.addEventListener("click", this.onPress)

            this.onDown = event => {
              this.touch = event.pointerType === "touch"
            }
            document.addEventListener("pointerdown", this.onDown)

            // CITE-8: a scroll leaves the tooltip over content it no longer
            // belongs to. Captured, since a scroll event does not bubble: the
            // transcript's own scrolling is the element's, not the document's.
            this.onScroll = () => this.close()
            document.addEventListener("scroll", this.onScroll, true)

            this.onKey = event => {
              if (event.key === "Escape") this.close()
            }
            window.addEventListener("keydown", this.onKey)

            // CITE-8: the citation itself going — a message re-rendered without
            // it, which is what a streaming draft is when the reply lands (UI-10)
            // — takes the tooltip with it, so no text outlives what it was about.
            // CITE-13: a citation arriving, or a `title` landing on one again,
            // loses it as it does, which is the streaming draft too.
            this.watcher = new MutationObserver(records => {
              if (this.anchor && !this.anchor.isConnected) this.close()
              if (records.some(record => this.retitles(record))) this.stripTitles()
            })
            this.watcher.observe(document.body, {
              childList: true,
              subtree: true,
              attributes: true,
              attributeFilter: ["title"]
            })
          },

          destroyed() {
            document.removeEventListener("pointerover", this.onOver)
            document.removeEventListener("pointerout", this.onOut)
            document.removeEventListener("click", this.onPress)
            document.removeEventListener("pointerdown", this.onDown)
            document.removeEventListener("scroll", this.onScroll, true)
            window.removeEventListener("keydown", this.onKey)
            this.watcher.disconnect()
          },

          // CITE-13: no citation carries the browser's own tooltip while this
          // hook runs.
          stripTitles() {
            for (const cite of document.querySelectorAll(".spec-cite[title]")) {
              cite.removeAttribute("title")
            }
          },

          // CITE-13: whether a mutation put a `title` on a citation — the
          // attribute itself, or a citation that arrived carrying one.
          retitles(record) {
            if (record.type === "attributes") return record.target.matches(".spec-cite")

            for (const node of record.addedNodes) {
              if (node.nodeType !== 1) continue
              if (node.matches(".spec-cite[title]") || node.querySelector(".spec-cite[title]")) {
                return true
              }
            }

            return false
          },

          // CITE-7, CITE-9: filled with the citation's own markup (CITE-3), shown
          // beside it, over the page, while the message itself is untouched.
          open(cite) {
            if (cite !== this.anchor) this.el.innerHTML = cite.dataset.tip || ""

            this.el.style.display = "block"
            this.anchor = cite
            this.place(cite)
          },

          close() {
            if (!this.anchor) return

            this.el.style.display = "none"
            this.el.innerHTML = ""
            this.anchor = null
          },

          // CITE-12: whether the pointer is on its way from the citation into
          // the tooltip, or on the tooltip itself. The tooltip takes no pointer
          // of its own (CITE-8), so a point over it is a point over the page
          // behind it — and the gap `place` leaves between the two, the pointer's
          // way across, is within this box too, by the width of that gap.
          nearTheTip(event) {
            return this.near(this.el.getBoundingClientRect(), event)
          },

          near(box, event) {
            return (
              event.clientX >= box.left - this.gap &&
              event.clientX <= box.right + this.gap &&
              event.clientY >= box.top - this.gap &&
              event.clientY <= box.bottom + this.gap
            )
          },

          // CITE-7: above the citation when there is room on screen and below it
          // otherwise, and inside the viewport on either count, so a citation at
          // the top of the transcript reads as well as one at the bottom.
          place(cite) {
            if (!this.el.offsetHeight) return

            const box = cite.getBoundingClientRect()
            const tip = this.el.getBoundingClientRect()
            const margin = this.gap
            const above = box.top - tip.height - margin

            const top = above >= margin ? above : box.bottom + margin
            const centred = box.left + box.width / 2 - tip.width / 2
            const most = window.innerWidth - tip.width - margin

            this.el.style.top = `${Math.max(top, margin)}px`
            this.el.style.left = `${Math.min(Math.max(centred, margin), Math.max(most, margin))}px`
          }
        }
      </script>
    </Layouts.app>
    """
  end

  attr :task, :map, required: true
  attr :chat, :map, required: true
  attr :marks, :map, required: true
  attr :parent_title, :string, required: true

  # UI-48: the header of a task chat, with the status the chat itself has —
  # the same derivation its own row in the chat list has (UI-46), so the header
  # and the row agree.
  defp task_header(assigns) do
    assigns = assign(assigns, :status, ChatStatus.for_chat(assigns.chat, assigns.marks))
    # WTREE-2: whether the chat still has a worktree, with the status beside it.
    assigns = assign(assigns, :worktree, Elia.Worktrees.exists?(assigns.chat.id))

    ~H"""
    <div id="task-header" class="border-b border-base-300 bg-base-200/40">
      <div class="mx-auto max-w-3xl space-y-1.5 px-4 py-2 text-xs sm:px-6">
        <div class="flex items-center gap-2">
          <ChatStatus.status_icon id="task-header-status" status={@status} />
          <%!-- WTREE-2: the mark a chat that still has a worktree gets. --%>
          <ChatStatus.worktree_mark :if={@worktree} id="task-header-worktree" />
          <span class="text-base-content/60">Task of</span>
          <.link
            navigate={~p"/c/#{@task.parent_id}"}
            id="task-parent-link"
            class="min-w-0 truncate font-medium text-primary transition hover:underline"
          >
            {@parent_title}
          </.link>
          <span class="ml-auto shrink-0 capitalize text-base-content/60">{@status}</span>
        </div>
      </div>
    </div>
    """
  end

  attr :title, :string, required: true
  attr :worktree, :boolean, default: false

  # UI-96, TITLE-1: the chat's own title, in a row above the context indicator
  # (CTX-1) and below the app header — a task chat's below its task header
  # (UI-48). It is the title the page title carries (TITLE-1, UI-3), so the two
  # cannot disagree, and it is one line: truncated rather than wrapped, with the
  # whole title on hover, so a long one cannot push the context indicator off
  # the screen.
  defp title_header(assigns) do
    ~H"""
    <div class="bg-base-200/40">
      <div class="mx-auto flex max-w-3xl items-center gap-1.5 px-4 pt-2 sm:px-6">
        <h1
          id="chat-title"
          title={@title}
          class="min-w-0 truncate text-sm font-semibold tracking-tight"
        >
          {@title}
        </h1>
        <%!-- WTREE-2: the mark a chat that still has a worktree gets, beside the
        title. --%>
        <ChatStatus.worktree_mark :if={@worktree} id="chat-worktree-header" />
      </div>
    </div>
    """
  end

  attr :total, :integer, required: true
  attr :context_length, :integer, default: nil
  attr :show, :boolean, required: true
  attr :buckets, :list, required: true
  attr :provider_tokens, :integer, default: nil
  # CTX-12: the prompt-cache part of the provider's figure, when it reported one.
  attr :cache_usage, :map, default: nil
  attr :elided, :integer, default: 0

  defp context_header(assigns) do
    assigns = assign(assigns, :percent, percent_of(assigns.total, assigns.context_length))

    ~H"""
    <div class="border-b border-base-300 bg-base-200/40">
      <div class="mx-auto max-w-3xl px-4 pt-2 sm:px-6">
        <div class="flex items-center justify-between gap-2">
          <button
            type="button"
            id="context-indicator"
            phx-click="toggle_context"
            aria-expanded={to_string(@show)}
            title="What makes up the context?"
            class="group flex items-center gap-1.5 rounded-lg px-2 py-1 text-xs transition hover:bg-base-300/60"
          >
            <.icon name="hero-cube" class="size-3.5 text-base-content/50" />
            <span class="font-medium text-base-content/70">Context</span>
            <span id="context-size" class="tabular-nums font-semibold">{format_tokens(@total)}</span>
            <span
              :if={@elided > 0}
              id="context-elided-badge"
              title={"#{@elided} tokens of this chat were elided by compaction and are not sent"}
              class="tabular-nums text-base-content/40"
            >
              (−{format_tokens(@elided)})
            </span>
            <span :if={@context_length} id="context-window" class="tabular-nums text-base-content/50">
              / {format_tokens(@context_length)}
            </span>
            <span :if={@percent} id="context-percent" class="tabular-nums text-base-content/50">
              {@percent}%
            </span>
            <span
              :if={@context_length}
              class="block h-1.5 w-16 overflow-hidden rounded-full bg-base-300/80"
            >
              <span
                id="context-bar"
                class={["block h-full rounded-full transition-all", context_bar_class(@percent)]}
                style={"width: #{@percent}%"}
              />
            </span>
            <.icon
              name={if @show, do: "hero-chevron-up", else: "hero-chevron-down"}
              class="size-3.5 text-base-content/40 transition group-hover:text-base-content"
            />
          </button>
          <%!-- UI-87: back to the last message. The browser's own action: no
                event, so it acts at once and needs no server state. --%>
          <button
            type="button"
            id="jump-to-end"
            phx-click={JS.dispatch("elia:scroll-bottom", to: "#transcript-scroll")}
            title="Jump to the latest message"
            aria-label="Jump to the latest message"
            class="shrink-0 rounded-lg p-1.5 text-base-content/50 transition hover:bg-base-300/60 hover:text-base-content"
          >
            <.icon name="hero-arrow-down-circle" class="size-4" />
          </button>
        </div>

        <div :if={@show} id="context-breakdown" class="space-y-2 pb-3 pt-2 text-xs">
          <p class="text-[11px] font-medium uppercase tracking-wider text-base-content/40">
            What makes up the context
          </p>
          <.context_bucket_list buckets={@buckets} />
          <%!-- COMPACT-26: the estimate is over the request view; the elided
                amount is shown but is not part of it. --%>
          <div
            :if={@elided > 0}
            id="context-elided"
            class="flex items-center justify-between gap-3 rounded-lg bg-base-200/60 px-3 py-1.5"
          >
            <span class="flex items-center gap-1.5 text-base-content/60">
              <.icon name="hero-eye-slash" class="size-3.5 shrink-0" />
              <span>Elided by compaction (not sent)</span>
            </span>
            <span class="tabular-nums text-base-content/60">−{format_tokens(@elided)}</span>
          </div>
          <div class="flex items-center justify-between border-t border-base-300/70 pt-2 text-base-content/70">
            <span>Estimated total</span>
            <span id="context-total" class="tabular-nums font-semibold">
              {format_tokens(@total)}
            </span>
          </div>
          <p
            :if={@provider_tokens}
            id="context-provider-usage"
            class="text-[11px] text-base-content/40"
          >
            The model API reported {format_tokens(@provider_tokens)} input tokens on the last
            reply.
          </p>
          <%!-- CTX-12, CTX-13: the cached part of that figure, only when the
                provider reported one. --%>
          <p
            :if={@cache_usage}
            id="context-cache-usage"
            class="text-[11px] text-base-content/40"
          >
            {cache_usage_text(@cache_usage)}
          </p>
        </div>
      </div>
    </div>
    """
  end

  attr :buckets, :list, required: true

  defp context_bucket_list(assigns) do
    ~H"""
    <ul class="space-y-1">
      <.context_bucket :for={bucket <- @buckets} bucket={bucket} />
    </ul>
    """
  end

  attr :bucket, :map, required: true

  defp context_bucket(%{bucket: %{children: children}} = assigns) when is_list(children) do
    ~H"""
    <li class="rounded-lg bg-base-100/70 px-3 py-1.5">
      <div class="flex items-center justify-between gap-3">
        <span class="font-medium">{@bucket.label}</span>
        <span class="tabular-nums text-base-content/60">{format_tokens(Context.bucket_tokens(@bucket))}</span>
      </div>
      <ul class="ml-3 space-y-0.5 border-l border-base-300 pl-3 pt-1">
        <.context_bucket :for={child <- @bucket.children} bucket={child} />
      </ul>
    </li>
    """
  end

  defp context_bucket(assigns) do
    ~H"""
    <li class="flex items-center justify-between gap-3 py-0.5 pl-3 text-base-content/80">
      <span class="flex min-w-0 items-center gap-1.5">
        <span class="truncate">{@bucket.label}</span>
        <span
          :if={@bucket.count && @bucket.count > 0}
          class="shrink-0 text-[10px] text-base-content/40"
        >
          {@bucket.count}
        </span>
      </span>
      <span class="tabular-nums text-base-content/60">{format_tokens(@bucket.tokens)}</span>
    </li>
    """
  end

  # CTX-12: the cached part of the input the provider reported, phrased for
  # whichever halves it gave (a provider may report reads only).
  defp cache_usage_text(%{read: read, write: write}) do
    reads =
      read > 0 && "#{format_tokens(read)} of them were read from the provider's prompt cache"

    writes =
      write > 0 &&
        "#{format_tokens(write)} #{if read > 0, do: "were written to it", else: "of them were written to the provider's prompt cache"}"

    [reads, writes] |> Enum.filter(&is_binary/1) |> Enum.join(", and ")
  end

  # CTX-10: the provider adjustment can be negative.
  defp format_tokens(tokens) when tokens < 0, do: "-#{format_tokens(-tokens)}"

  defp format_tokens(tokens) when tokens >= 1_000_000,
    do: "#{Float.round(tokens / 1_000_000, 1) |> trim_float()}M"

  defp format_tokens(tokens) when tokens >= 1000, do: "#{div(tokens, 1000)}K"
  defp format_tokens(tokens), do: "#{tokens}"

  defp percent_of(_tokens, nil), do: nil

  defp percent_of(tokens, window) when is_integer(window) and window > 0,
    do: min(100, div(tokens * 100 + window - 1, window))

  defp context_bar_class(nil), do: ""
  defp context_bar_class(percent) when percent <= 60, do: "bg-success"
  defp context_bar_class(percent) when percent <= 85, do: "bg-warning"
  defp context_bar_class(_percent), do: "bg-error"

  defp trim_float(float) do
    if float == Float.round(float), do: trunc(float), else: float
  end

  # UPLOAD-12, FLINK-5: a file a message carries, as a chip. It is a link to the
  # file's Files page in the chat's own workspace when that page could show it —
  # which it can, the file having been written into that workspace as the message
  # was sent (UPLOAD-6) — and the path alone when it could not.
  attr :path, :string, required: true
  attr :links, :map, default: nil

  defp attachment(assigns) do
    ~H"""
    <%= if href = FileLinks.url(@links, @path) do %>
      <.link patch={href} class={attachment_class()}>
        <.icon name="hero-document" class="size-3.5 shrink-0 opacity-70" />
        <span class="max-w-48 truncate">{@path}</span>
      </.link>
    <% else %>
      <span class={attachment_class()}>
        <.icon name="hero-document" class="size-3.5 shrink-0 opacity-70" />
        <span class="max-w-48 truncate">{@path}</span>
      </span>
    <% end %>
    """
  end

  defp attachment_class do
    "flex items-center gap-1.5 rounded-xl border border-base-300 bg-base-200/60 px-2.5 py-1 text-xs text-base-content/80 transition hover:border-base-content/20 hover:text-base-content"
  end

  # ISOL-17, ISOL-31, UI-69, UI-101: a prompt says the command runs unjailed
  # exactly when that call will run unjailed — the jail its step carried, which
  # the session sent with it (SESS-6) — so a switch flipped while the call waits
  # changes what the chat's next calls do, not what this prompt says. A call
  # whose jail the session never said falls back to the chat's setting, as does a
  # call that asked for no jail itself.
  defp unjailed?(item, jail) do
    # The call's own jail is its step's, where the session said it (SESS-6); the
    # chat's setting of the moment is what is left when nothing did — a card
    # built from a chat saved before this, or one whose call the user is not
    # deciding on.
    step_jail = Map.get(item, :jail)
    step_jail = if is_boolean(step_jail), do: step_jail, else: jail

    not step_jail or Map.get(Map.get(item, :input) || %{}, "jail") == false
  end

  # ISOL-17: the jail a call will run under, put on its item where the session
  # has said it, so an item the clock or a rebuild sends again keeps the mark.
  defp with_call_jail(socket, call_id, call) do
    case Map.fetch(socket.assigns.awaiting_jail, call_id) do
      {:ok, jail} -> Map.put(call, :jail, jail)
      :error -> call
    end
  end

  attr :item, :map, required: true
  attr :jail, :boolean, default: true
  # FLINK-1, FLINK-5: where this chat's mentions resolve.
  attr :links, :map, default: nil
  # UI-114: the chats the page's list holds, for the title an `await_task`
  # card's link is labelled with.
  attr :chats, :list, default: []

  defp item(%{item: %{kind: :user}} = assigns) do
    ~H"""
    <div class="flex flex-col items-end gap-1.5">
      <div
        :if={@item.text != ""}
        class="max-w-[85%] whitespace-pre-wrap rounded-2xl rounded-br-md bg-primary px-4 py-2.5 text-sm text-primary-content"
      >
        {@item.text}
      </div>
      <%!-- UPLOAD-12: the files this message carries, one chip each — a link to
      that file's Files page in the chat's own workspace (FLINK-5) — from a
      message just sent and from the saved chat alike. --%>
      <div
        :if={Map.get(@item, :attachments, []) != []}
        id={"attachments-#{@item.id}"}
        class="flex flex-wrap justify-end gap-1.5"
      >
        <.attachment :for={path <- Map.get(@item, :attachments, [])} path={path} links={@links} />
      </div>
    </div>
    """
  end

  defp item(%{item: %{kind: :assistant}} = assigns) do
    ~H"""
    <div class="markdown text-sm leading-relaxed">{EliaWeb.Markdown.to_html(@item.text, @links)}</div>
    """
  end

  # COMPACT-19, COMPACT-25: the folded summary stands in for the turns the model
  # was not sent, rendered where they end so the compression is visible in place.
  defp item(%{item: %{kind: :summary}} = assigns) do
    ~H"""
    <details
      id="compaction-summary"
      open
      class="group/summary rounded-xl border border-dashed border-base-300 bg-base-200/40 px-3 py-2 text-xs"
    >
      <summary class="flex cursor-pointer list-none items-center gap-1.5 font-medium text-base-content/70">
        <.icon name="hero-archive-box" class="size-3.5 shrink-0 text-base-content/50" />
        <span>Earlier turns summarized</span>
        <span id="compaction-summary-length" class="font-normal text-base-content/40">
          {length(String.split(@item.text))} words
        </span>
        <.icon name="hero-chevron-right" class="size-3 transition group-open/summary:rotate-90" />
      </summary>
      <div
        id="compaction-summary-text"
        class="mt-1.5 ml-1.5 whitespace-pre-wrap border-l-2 border-base-300 pl-3 text-base-content/70"
      >
        {@item.text}
      </div>
    </details>
    """
  end

  # UI-29, UI-30: collapsed by default; the client keeps `open` across patches
  # so an expanded streaming block stays expanded.
  defp item(%{item: %{kind: :reasoning}} = assigns) do
    assigns =
      assign(assigns,
        streaming: Map.get(assigns.item, :streaming, false),
        words: length(String.split(assigns.item.text))
      )

    ~H"""
    <details
      class="group/reasoning text-xs text-base-content/50"
      phx-mounted={JS.ignore_attributes("open")}
    >
      <summary class="reasoning-summary inline-flex cursor-pointer list-none items-center gap-1.5 rounded-md py-0.5 pr-1.5 transition hover:text-base-content/80">
        <.icon name="hero-light-bulb" class={["size-3.5 shrink-0", @streaming && "animate-pulse"]} />
        <span class="font-medium">{if @streaming, do: "Reasoning…", else: "Reasoning"}</span>
        <span class="text-base-content/40">· {@words} {if @words == 1, do: "word", else: "words"}</span>
        <.icon name="hero-chevron-right" class="size-3 transition group-open/reasoning:rotate-90" />
      </summary>
      <div class="reasoning-text mt-1 ml-1.5 whitespace-pre-wrap border-l-2 border-base-300 pl-3 italic">
        {@item.text}
      </div>
    </details>
    """
  end

  defp item(%{item: %{kind: :tool}} = assigns) do
    # FLINK-4: resolved once per render — the path a card links, if any.
    assigns = assign(assigns, tool_link: EliaWeb.FileLinks.card_url(assigns.links, assigns.item))
    # UI-114: the child an `await_task` call waits for, as the link its card
    # carries, or nil.
    assigns = assign(assigns, subtask: subtask_link(assigns))
    assigns = assign(assigns, snapshot: snapshot_view(assigns.item))
    assigns = assign(assigns, picture: picture_view(assigns.links, assigns.item))

    ~H"""
    <div class={[
      "overflow-hidden rounded-xl border text-sm transition",
      @item.status in [:awaiting_approval, :awaiting_input] &&
        "border-warning/60 shadow-sm shadow-warning/10",
      @item.status not in [:awaiting_approval, :awaiting_input] && "border-base-300"
    ]}>
      <div class="flex items-center justify-between gap-3 bg-base-200/60 px-3 py-2">
        <div class="flex min-w-0 items-center gap-2">
          <.icon name={tool_icon(@item.name)} class="size-4 shrink-0 text-base-content/60" />
          <span class="font-medium">{@item.name}</span>
        </div>
        <.tool_badge status={@item.status} is_error={@item.is_error} />
      </div>
      <%!-- UI-83: a question is prose, so its card's text wraps; every other
      card keeps the sideways scroll that keeps a command's columns readable.
      FLINK-4: a card whose input has a `path` links it — `cd` is the tool that
      has one — when the Files page could show it (FLINK-5); UI-114: an
      `await_task` card's summary is the chat it waits for, as a link; every
      other card's summary is text, as before. --%>
      <%!-- UI-98, UI-99: a `shell` command that runs over more than one line is
      collapsed to its first line, one press away from the whole thing, and open
      while the call waits for approval, so what is approved is readable. --%>
      <details
        :if={multi_line_command(@item)}
        id={"command-#{@item.call_id}"}
        open={@item.status == :awaiting_approval}
        class="group/command"
      >
        <summary class="flex cursor-pointer list-none items-center gap-1.5 px-3 py-2 font-mono text-xs leading-relaxed">
          <.icon
            name="hero-chevron-right"
            class="size-3 shrink-0 text-base-content/40 transition group-open/command:rotate-90"
          />
          <span class="select-none text-base-content/40">$ </span>
          <span class="min-w-0 overflow-x-auto whitespace-pre">{hd(command_lines(@item))}</span>
          <span class="shrink-0 select-none text-base-content/40">…</span>
          <span class="shrink-0 font-sans text-base-content/50">{length(command_lines(@item))} lines</span>
        </summary>
        <pre
          id={"command-full-#{@item.call_id}"}
          class="overflow-x-auto border-t border-base-300 bg-base-200/30 px-3 py-2 font-mono text-xs leading-relaxed"
        >{Enum.join(command_lines(@item), "\n")}</pre>
      </details>
      <pre
        :if={!multi_line_command(@item)}
        class={[
          "px-3 py-2 font-mono text-xs leading-relaxed",
          if(asks?(@item.name),
            do: "whitespace-pre-wrap break-words",
            else: "overflow-x-auto"
          )
        ]}
      ><span :if={@item.name == "shell"} class="select-none text-base-content/40">$ </span><a
        :if={@tool_link}
        id={"tool-path-#{@item.call_id}"}
        href={@tool_link}
        class="underline decoration-dotted underline-offset-2 transition hover:decoration-solid"
      >{tool_summary(@item)}</a><a
        :if={@subtask}
        id={"subtask-link-#{@item.call_id}"}
        href={@subtask.url}
        title="Open the sub-task chat"
        class="underline decoration-dotted underline-offset-2 transition hover:decoration-solid"
      >{@subtask.label}</a><span :if={is_nil(@tool_link) and is_nil(@subtask)}>{tool_summary(@item)}</span></pre>
      <%!-- VISION-16: a call that looked at a picture (VISION-12) shows the
      picture itself, served from the chat's own workspace, and a press opens it
      in the viewer like any other picture of the transcript (IMG-1). The
      attribute is what the `.ZoomImage` hook delegates on. --%>
      <div
        :if={@picture}
        id={"image-#{@item.call_id}"}
        class="border-t border-base-300 bg-base-200/40 px-3 py-2"
      >
        <img
          src={@picture.url}
          alt={@picture.path}
          data-transcript-image
          class="max-h-96 w-auto rounded-lg border border-base-300"
        />
      </div>
      <%!-- UI-75, ASK-4, ASK-6: a question, answered with one click or in the
      user's own words. It goes when the answer does. NET-32: a host request is
      one too — its buttons are the decision it asks for. --%>
      <div
        :if={asks?(@item.name) && @item.status == :awaiting_input}
        id={"answer-#{@item.call_id}"}
        class="border-t border-base-300 px-3 py-2"
      >
        <div :if={answer_options(@item) != []} class="flex flex-wrap gap-2">
          <button
            :for={{option, index} <- Enum.with_index(answer_options(@item))}
            type="button"
            id={"answer-#{@item.call_id}-#{index}"}
            phx-click="answer"
            phx-value-id={@item.call_id}
            phx-value-answer={option}
            class="rounded-lg border border-primary/40 bg-primary/10 px-3 py-1 text-xs font-medium text-primary transition hover:bg-primary/20 active:scale-95"
          >
            {option}
          </button>
        </div>
        <form
          id={"answer-form-#{@item.call_id}"}
          phx-submit="answer"
          phx-value-id={@item.call_id}
          class={[
            "flex items-center gap-2",
            answer_options(@item) != [] && "mt-2"
          ]}
        >
          <input
            type="text"
            name="answer"
            id={"answer-text-#{@item.call_id}"}
            autocomplete="off"
            placeholder="Or answer in your own words"
            class="w-full rounded-lg border border-base-300 bg-base-100 px-2 py-1 text-xs focus:border-primary focus:outline-none"
          />
          <button
            type="submit"
            class="shrink-0 rounded-lg bg-primary px-3 py-1 text-xs font-medium text-primary-content transition hover:brightness-110 active:scale-95"
          >
            Answer
          </button>
        </form>
      </div>
      <%!-- UI-43: task card --%>
      <details
        :if={@item.name == "spawn_task" && is_binary(@item.input["brief"])}
        id={"task-brief-#{@item.call_id}"}
        open={@item.status == :awaiting_approval}
        class="group/brief border-t border-base-300"
      >
        <summary class="flex cursor-pointer list-none items-center gap-1 px-3 py-1.5 text-xs text-base-content/60 hover:text-base-content">
          <.icon name="hero-chevron-right" class="size-3 transition group-open/brief:rotate-90" />
          Brief
        </summary>
        <div class="max-h-96 overflow-auto whitespace-pre-wrap bg-base-200/40 px-3 py-2 text-xs leading-relaxed">
          {@item.input["brief"]}
        </div>
      </details>
      <div
        :if={@item.status == :awaiting_approval}
        class="flex items-center justify-end gap-2 border-t border-base-300 px-3 py-2"
      >
        <span class="mr-auto text-xs text-base-content/60">
          Allow this?
          <%!-- ISOL-17, ISOL-31, UI-69, UI-101: the state is visible at the moment it matters. --%>
          <span
            :if={unjailed?(@item, @jail)}
            id={"unjailed-#{@item.call_id}"}
            class="font-medium text-warning"
          >
            It runs unjailed.
          </span>
        </span>
        <button
          id={"always-allow-#{@item.call_id}"}
          phx-click="always_allow"
          phx-value-tool={@item.name}
          title={"Approve this and every later #{@item.name} call in this chat"}
          class="rounded-lg px-3 py-1 text-xs font-medium text-base-content/70 transition hover:bg-base-300"
        >
          Always allow
        </button>
        <button
          id={"deny-#{@item.call_id}"}
          phx-click="deny"
          phx-value-id={@item.call_id}
          class="rounded-lg px-3 py-1 text-xs font-medium transition hover:bg-base-300"
        >
          Deny
        </button>
        <button
          id={"approve-#{@item.call_id}"}
          phx-click="approve"
          phx-value-id={@item.call_id}
          class="rounded-lg bg-primary px-3 py-1 text-xs font-medium text-primary-content transition hover:brightness-110"
        >
          Approve
        </button>
      </div>
      <details
        :if={@item.output}
        id={"output-#{@item.call_id}"}
        open={asks?(@item.name)}
        class="group border-t border-base-300"
      >
        <summary class="flex cursor-pointer list-none items-center gap-1 px-3 py-1.5 text-xs text-base-content/60 hover:text-base-content">
          <.icon name="hero-chevron-right" class="size-3 transition group-open:rotate-90" /> Output
        </summary>
        <pre class={
          [
            "max-h-96 overflow-auto bg-base-200/40 px-3 py-2 font-mono text-xs leading-relaxed",
            # UI-83: the answer a question got wraps like the question itself.
            asks?(@item.name) && "whitespace-pre-wrap break-words",
            @item.is_error && "text-error"
          ]
        }>{@item.output}</pre>
      </details>
      <%!-- SNAP-10, SNAP-11, SNAP-15, SNAP-16: the files the call changed and
      their diff, read from the snapshots the call was bracketed by (SNAP-12),
      so a card still shows what it did after later calls have moved the tree
      on. Each file is a toggle of its own, showing its own part of the pair's
      diff with the lines it adds and removes; a diff is long, so it is one
      click, and it is coloured as a diff by the file viewer's own hook, whose
      colours come from the theme, so its lines are told apart in either one
      (SNAP-13, SNAP-14). --%>
      <div
        :if={@snapshot.files != []}
        id={"snapshot-#{@item.call_id}"}
        class="border-t border-base-300 bg-base-200/40 px-3 py-2 text-xs leading-relaxed"
      >
        <div class="flex items-center gap-1 text-base-content/60">
          <.icon name="hero-document-magnifying-glass" class="size-3" />{@snapshot.label}
        </div>
        <ul class="mt-1 space-y-0.5 font-mono">
          <li :for={{file, index} <- Enum.with_index(@snapshot.files)}>
            <details :if={file.diff} class="group">
              <summary class="flex cursor-pointer list-none items-center gap-1 text-base-content/60 hover:text-base-content">
                <.icon
                  name="hero-chevron-right"
                  class="size-3 shrink-0 transition group-open:rotate-90"
                />
                <span class="shrink-0">{file.status}</span>
                <span class="min-w-0 flex-1 truncate text-base-content/80">{file.path}</span>
                <span class="shrink-0 text-success">+{file.added}</span>
                <span class="shrink-0 text-error">-{file.removed}</span>
              </summary>
              <pre
                id={"diff-#{@item.call_id}-#{index}"}
                phx-hook="Highlight"
                data-language="diff"
                class="snapshot-diff mt-1 max-h-96 overflow-auto whitespace-pre font-mono"
              >{file.diff}</pre>
            </details>
            <div :if={is_nil(file.diff)} class="flex items-center gap-1">
              <span class="text-base-content/60">{file.status}</span>
              <span class="min-w-0 truncate">{file.path}</span>
            </div>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  # UI-12, UI-73: notices and errors render as rows; the kind is on the element
  # so a test can tell them apart (UI-73).
  defp item(%{item: %{kind: kind}} = assigns) when kind in [:notice, :error] do
    ~H"""
    <div
      data-kind={@item.kind}
      class={[
        "flex items-center gap-2 rounded-lg px-3 py-2 text-xs",
        @item.kind == :error && "bg-error/10 text-error",
        @item.kind == :notice && "bg-base-200 text-base-content/70"
      ]}
    >
      <.icon
        name={
          if @item.kind == :error, do: "hero-exclamation-triangle", else: "hero-information-circle"
        }
        class="size-4 shrink-0"
      />
      {@item.text}
    </div>
    """
  end

  attr :id, :string, required: true
  attr :at, :any, default: nil
  attr :now, :any, required: true

  # MSGAT-5, MSGAT-6: when an item was added, small and dim, in relative form
  # with the exact moment on hover; `now` is the page's tick, so the text keeps
  # up with the clock. An item with no stamp shows nothing (MSGAT-7).
  defp item_time(%{at: %DateTime{}} = assigns) do
    ~H"""
    <time
      id={@id}
      datetime={DateTime.to_iso8601(@at)}
      title={Calendar.strftime(@at, "%Y-%m-%d %H:%M:%S UTC")}
      class="shrink-0 text-[11px] tabular-nums text-base-content/40"
    >
      {EliaWeb.TimeAgo.format(@at, @now)}
    </time>
    """
  end

  defp item_time(assigns), do: ~H""

  attr :id, :string, required: true
  attr :index, :integer, required: true

  # FORK-1, FORK-8: the control a message carries, in the line under it: it
  # forks the chat at that message, which opens the fork (FORK-8). One per
  # message, and none on a tool call.
  defp fork_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      phx-click="fork"
      phx-value-index={@index}
      title="Fork this chat from here"
      class="inline-flex shrink-0 items-center gap-1 rounded-md px-1.5 py-0.5 text-[11px] text-base-content/40 transition hover:bg-base-200 hover:text-base-content"
    >
      <.icon name="hero-arrow-turn-up-right" class="size-3.5" />
      <span>Fork</span>
    </button>
    """
  end

  attr :item, :map, required: true

  # COMPACT-25: what the model was sent of this item. The
  # UI never implies the model saw something it did not.
  defp item_meta(assigns) do
    assigns =
      assigns
      |> assign(:id, request_id(assigns.item))
      |> assign(:label, request_label(assigns.item))
      |> assign(:pruned, pruned?(assigns.item))
      |> assign(:pinned, Map.get(assigns.item, :pinned, false))

    ~H"""
    <div class="flex items-center gap-2 text-[11px]">
      <span
        :if={@label}
        id={"status-#{@id}"}
        class={
          [
            "flex items-center gap-1 text-base-content/45",
            # UI-56: an item the model was not sent is dimmed, so its note reads as
            # a chip rather than fading with it.
            @pruned && "rounded-md bg-base-200 px-1.5 py-0.5 font-medium text-base-content/70"
          ]
        }
      >
        <.icon name={request_icon(request_status(@item))} class="size-3 shrink-0" />
        <span>{@label}</span>
        <span :if={Map.get(@item, :elided) > 0} class="tabular-nums">
          −{format_tokens(@item.elided)} tokens
        </span>
      </span>
      <%!-- UI-88, COMPACT-21: an item the model was not sent in full is pinned
      here, so no compaction rule elides its message from then on — and a pinned
      item offers the button that takes the pin back. --%>
      <button
        :if={(@label != nil || @pinned) && Map.get(@item, :pin_index) != nil}
        type="button"
        id={"pin-#{@id}"}
        phx-click="pin"
        phx-value-index={@item.pin_index}
        phx-value-on={to_string(not @pinned)}
        aria-pressed={to_string(@pinned)}
        title={
          if @pinned,
            do: "Pinned: the model is always sent it. Click to unpin.",
            else: "Pin so the model is always sent it"
        }
        class={[
          "flex items-center gap-1 rounded-md border px-1.5 py-0.5 font-medium transition active:scale-95",
          if(@pinned,
            do: "border-primary/40 bg-primary/10 text-primary",
            else:
              "border-base-300 text-base-content/55 hover:border-base-content/25 hover:text-base-content"
          )
        ]}
      >
        <.icon
          name={if @pinned, do: "hero-bookmark-solid", else: "hero-bookmark"}
          class="size-3 shrink-0"
        />
        <span>{if @pinned, do: "Pinned", else: "Pin"}</span>
      </button>
    </div>
    """
  end

  # SNAP-10, SNAP-11, SNAP-15, SNAP-16: a call's changed files with each one's
  # own part of the pair's diff and the lines it adds and removes, all read from
  # the snapshots the call was bracketed by and saved with the chat, rather than
  # from the working tree, which a later call has moved on (SNAP-12). A pair
  # that changed nothing has no list at all, and a call saved without a pair
  # (SNAP-7) is one that changed nothing — so a chat from before this feature
  # renders exactly as it did.
  defp snapshot_view(item) do
    case Map.get(item, :snapshot) do
      %{files: [_ | _] = files} = pair ->
        %{files: Snapshot.files_with_diffs(pair), label: snapshot_label(files)}

      _none ->
        %{files: [], label: nil}
    end
  end

  defp snapshot_label([_one]), do: "1 file changed"
  defp snapshot_label(files), do: "#{length(files)} files changed"

  # VISION-16: the picture a call looked at (VISION-12), read from the chat's own
  # workspace through the route that serves a preview's bytes (EXPL-24), so the
  # transcript shows the look was of that picture and no other. A card whose
  # file the route would not serve carries no picture rather than a broken one.
  defp picture_view(links, item) do
    with %{path: path} = image <- Map.get(item, :image),
         url when is_binary(url) <- EliaWeb.FileLinks.raw_url(links, path) do
      Map.put(image, :url, url)
    else
      _none -> nil
    end
  end

  defp request_id(%{kind: :tool, call_id: id}), do: "call-#{id}"
  defp request_id(%{index: index, block: block}) when is_integer(block), do: "m#{index}-#{block}"
  defp request_id(%{index: index}), do: "m#{index}"
  defp request_id(_item), do: "item"

  # UI-56: an item the model was not sent at all is dimmed in the transcript; one
  # it was sent, or got only part of (truncated), is not. The wrapper's
  # `data-request-status` and the note (UI-51) come from this one rule.
  defp pruned?(item), do: request_status(item) in [:elided, :summarized]

  # FORK-1: the message a fork is taken at, when this item is the one that
  # carries the control — a user message, or the last text block of a reply. A
  # tool card carries none, and neither does a message the harness wrote.
  defp fork_index(item), do: Map.get(item, :fork_index)

  # FORK-1: the index of the last block of a message that has text in it, so the
  # control goes on the block a reply ends with.
  defp last_text_block(content) do
    content
    |> Enum.with_index()
    |> Enum.filter(fn
      {%{type: :text, text: text}, _i} -> text != ""
      _other -> false
    end)
    |> List.last()
    |> case do
      {_block, i} -> i
      nil -> nil
    end
  end

  defp request_status(%{request_status: :summarized}), do: :summarized
  defp request_status(%{block_status: :elided}), do: :elided
  defp request_status(%{request_status: :truncated}), do: :truncated
  defp request_status(%{request_status: :elided}), do: :elided
  defp request_status(_item), do: :sent

  # A block-level rule (dropped reasoning, an elided tool result) decides for the
  # block, unless a summary stands in for the whole message (COMPACT-25).
  defp request_label(item) do
    case request_status(item) do
      :summarized -> "Summarized for the model"
      :truncated -> "Truncated for the model"
      :elided -> "Not sent to the model"
      :sent -> nil
    end
  end

  defp request_icon(:truncated), do: "hero-scissors"
  defp request_icon(_status), do: "hero-eye-slash"

  attr :status, :atom, required: true
  attr :is_error, :boolean, default: false

  defp tool_badge(assigns) do
    {label, class} =
      case {assigns.status, assigns.is_error} do
        {:awaiting_approval, _} -> {"Needs approval", "bg-warning/15 text-warning"}
        {:awaiting_input, _} -> {"Needs your answer", "bg-warning/15 text-warning"}
        {:answered, _} -> {"Answered", "bg-info/15 text-info"}
        {:approved, _} -> {"Approved", "bg-info/15 text-info"}
        {:running, _} -> {"Running", "bg-info/15 text-info animate-pulse"}
        {:done, true} -> {"Failed", "bg-error/15 text-error"}
        {:done, false} -> {"Done", "bg-success/15 text-success"}
        _ -> {"Pending", "bg-base-300 text-base-content/60"}
      end

    assigns = assign(assigns, label: label, class: class)

    ~H"""
    <span class={["rounded-full px-2 py-0.5 text-[11px] font-medium", @class]}>{@label}</span>
    """
  end

  defp tool_icon("shell"), do: "hero-command-line"

  defp tool_icon("spawn_task"), do: "hero-rectangle-stack"
  defp tool_icon("ask_user"), do: "hero-chat-bubble-left-right"
  defp tool_icon("request_network_host"), do: "hero-globe-alt"
  defp tool_icon(_name), do: "hero-wrench-screwdriver"

  defp tool_summary(%{name: "shell", input: %{"command" => command}}), do: command

  defp tool_summary(%{name: "spawn_task", input: %{"title" => title}}) when is_binary(title),
    do: title

  # TITLE-5, UI-74: naming the chat reads as its own one-line summary rather
  # than as raw JSON (UI-15), as `spawn_task` does (UI-43).
  defp tool_summary(%{name: "set_title", input: %{"title" => title}}) when is_binary(title),
    do: title

  # UI-76: a question card is its question, not its JSON.
  defp tool_summary(%{name: "ask_user", input: %{"question" => question}})
       when is_binary(question),
       do: question

  # NET-32: a host request reads as the host and what it is wanted for.
  defp tool_summary(%{name: "request_network_host", input: %{"host" => host} = input})
       when is_binary(host) do
    case input["reason"] do
      reason when is_binary(reason) and reason != "" -> host <> " — " <> reason
      _none -> host
    end
  end

  defp tool_summary(%{input: %{"path" => path}}), do: path
  defp tool_summary(%{input: input}) when input == %{}, do: "(no input)"
  defp tool_summary(%{input: input}), do: Jason.encode!(input, pretty: true)

  # UI-114: the child an `await_task` call waits for (SUBTASK-27), as the link
  # its card's summary carries — or nil for a call that names no chat (STORE-4),
  # whose card keeps the summary UI-15 gives every other call.
  defp subtask_link(assigns) do
    with %{name: "await_task", input: %{"task_id" => id}} <- assigns.item,
         true <- is_binary(id) and Elia.Store.valid_id?(id) do
      %{url: "/c/#{id}", label: subtask_label(assigns, id)}
    else
      _none -> nil
    end
  end

  # UI-114: the awaited chat's own title as the page's chat list has it (UI-45,
  # STORE-33), or its id when the list does not hold it.
  defp subtask_label(assigns, id) do
    chats = assigns |> Map.get(:chats, []) |> List.wrap()

    case Enum.find(chats, &(Map.get(&1, :id) == id)) do
      %{title: title} when is_binary(title) and title != "" -> title
      _none -> id
    end
  end

  # UI-98: a `shell` command that runs over more than one line is shown by its
  # first line, with the whole thing one press away, so a heredoc doesn't fill
  # the transcript. Its lines, trailing blank ones dropped; nil for a card that
  # isn't a shell command.
  defp command_lines(%{name: "shell", input: %{"command" => command}})
       when is_binary(command),
       do: command |> String.trim_trailing() |> String.split("\n")

  defp command_lines(_item), do: nil

  defp multi_line_command(item) do
    case command_lines(item) do
      nil -> false
      [_one] -> false
      _lines -> true
    end
  end

  # UI-75: the choices of a question, in the order given, without an empty one
  # (which would be a button with no label).
  defp answer_options(%{input: %{"options" => options}}) when is_list(options),
    do: Enum.filter(options, &(is_binary(&1) and String.trim(&1) != ""))

  defp answer_options(%{name: "request_network_host"}), do: @host_decisions

  defp answer_options(_item), do: []

  # NET-32: the card's own decisions — the first of them is the answer that
  # allows the host (NET-33).
  defp asks?(name), do: name == "ask_user" or name == "request_network_host"

  ## Events

  @impl true
  # UPLOAD-5, UPLOAD-10, UI-22: a message is what the user wrote and the files
  # they attached, either of them all of it — and the files are written into the
  # chat's own workspace as it is sent.
  def handle_event("send", %{"chat" => %{"text" => text}}, socket) do
    text = String.trim(text)
    {done, in_progress} = uploaded_entries(socket, :uploads)

    case write_uploads(socket, Enum.reverse(done), in_progress) do
      {:ok, []} when text == "" -> {:noreply, socket}
      {:ok, attachments} -> send_message(socket, text, attachments)
      {:error, message} -> {:noreply, assign(socket, upload_error: message)}
    end
  end

  # UPLOAD-1, UPLOAD-2: the form that holds the picker reports the entries it
  # picked; LiveView holds them to the upload config and renders what it kept in
  # the composer, so the view itself has nothing to do here but drop a message
  # about the files that were there before this change (UPLOAD-2, UPLOAD-9).
  def handle_event("validate_uploads", _params, socket) do
    {:noreply, assign(socket, upload_error: nil)}
  end

  # UPLOAD-3: dropping a file from the message being written. Nothing has been
  # written to the workspace yet, so nothing is left behind by it — and a
  # message about what was wrong with the files goes with it (UPLOAD-2).
  def handle_event("remove_upload", %{"ref" => ref}, socket) do
    {:noreply, socket |> cancel_upload(:uploads, ref) |> assign(upload_error: nil)}
  end

  def handle_event("toggle_context", _params, socket) do
    {:noreply, assign(socket, show_context: !socket.assigns.show_context)}
  end

  # UI-97: the composer toolbar's chat menu. A second press, a click outside it
  # and Escape all shut it again; a page it leads to shuts it by leaving, and
  # the done control (UI-79) leaves it open, since the user just read it.
  def handle_event("toggle_menu", _params, socket) do
    {:noreply, assign(socket, menu_open: !socket.assigns.menu_open)}
  end

  def handle_event("close_menu", _params, socket) do
    {:noreply, assign(socket, menu_open: false)}
  end

  # DONE-4, DONE-5, UI-79: mark this chat done, or reopen it. Neither needs a
  # confirmation: a done chat is continued by the next message anyway (DONE-9),
  # and nothing refuses it, a task chat included (DONE-3). The flag itself
  # arrives back through `{:done, on?}` (SESS-35).
  def handle_event("toggle_done", _params, socket) do
    {:ok, done} = Agent.set_done(socket.assigns.session_id, !socket.assigns.done)
    {:noreply, socket |> assign(done: done) |> refresh_listed()}
  end

  # UI-60: switch the transcript between the full and the compact view, and ask
  # the browser to remember the choice.
  def handle_event("toggle_view", _params, socket) do
    on = not socket.assigns.compact_view

    {:noreply,
     socket
     |> set_compact_view(on)
     |> push_event("view:remember", %{on: on})}
  end

  # UI-60: the stored choice, and the "Review" button (UI-62), arrive as values.
  def handle_event("set_compact_view", params, socket) do
    {:noreply, set_compact_view(socket, params["on"] in [true, "true"])}
  end

  # COMPACT-10
  def handle_event("compact", _params, socket) do
    case Agent.compact(socket.assigns.session_id) do
      :ok ->
        {:noreply, socket}

      {:error, :busy} ->
        {:noreply, put_flash(socket, :error, "Elia is working; try again in a moment.")}
    end
  end

  # UI-88, COMPACT-21: pin (or unpin) the message an item belongs to, so no
  # compaction rule elides it. The session saves the pin and broadcasts the new
  # state (SESS-25, COMPACT-24), which re-derives the transcript and the estimate.
  def handle_event("pin", %{"index" => index} = params, socket) when is_binary(index) do
    case Integer.parse(index) do
      {index, ""} ->
        Agent.set_pin(socket.assigns.session_id, index, nil, params["on"] in [true, "true"])
        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  # FORK-1, FORK-8, FORK-9: the control on a message forks the chat there and
  # opens the fork, and a message a chat does not fork at is refused with what
  # is wrong with it. FORK-3: the message's text goes to the fork's box with the
  # navigation — as that chat's own browser draft (UI-89), which the composer's
  # hook writes before the page follows the redirect, since the box is the
  # browser's and nothing of a draft reaches a saved chat.
  def handle_event("fork", %{"index" => index}, socket) when is_binary(index) do
    case Integer.parse(index) do
      {index, ""} ->
        case Elia.Fork.create(socket.assigns.session_id, index) do
          {:ok, fork} ->
            socket =
              socket
              |> push_event("chat:fork", %{id: fork.id, draft: fork.draft})
              |> push_navigate(to: ~p"/c/#{fork.id}")

            {:noreply, socket}

          {:error, message} ->
            {:noreply, put_flash(socket, :error, message)}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("approve", %{"id" => call_id}, socket) do
    Agent.approve(socket.assigns.session_id, call_id)
    {:noreply, socket}
  end

  def handle_event("deny", %{"id" => call_id}, socket) do
    Agent.deny(socket.assigns.session_id, call_id)
    {:noreply, socket}
  end

  # UI-75, ASK-4, ASK-6: the user's answer to a question — an option's button
  # (its text is the value) or the text field. A blank one is not sent.
  def handle_event("answer", %{"id" => call_id} = params, socket) do
    answer = params["answer"] || ""

    if String.trim(answer) != "" do
      Agent.answer(socket.assigns.session_id, call_id, answer)
    end

    {:noreply, socket}
  end

  # UI-40, APPR-11: the chat's "Always allow" button turns auto-approval on for
  # this chat (the switches themselves are on the chat settings page, CSET-5).
  def handle_event("always_allow", %{"tool" => tool}, socket) do
    set_auto_approve(socket, tool, true)
  end

  def handle_event("stop", _params, socket) do
    Agent.stop(socket.assigns.session_id)
    {:noreply, socket}
  end

  # UI-57, SESS-27: the user's decision on a turn paused at a limit.
  def handle_event("resume", _params, socket) do
    Agent.resume(socket.assigns.session_id)
    {:noreply, socket}
  end

  def handle_event("fail_task", _params, socket) do
    Agent.fail_task(socket.assigns.session_id)
    {:noreply, socket}
  end

  defp noreply(socket), do: {:noreply, socket}

  defp set_auto_approve(socket, tool, on?) do
    case Agent.set_auto_approve(socket.assigns.session_id, tool, on?) do
      :ok ->
        {:noreply, socket}

      {:error, :not_approvable} ->
        {:noreply, put_flash(socket, :error, "#{tool} never asks for approval.")}
    end
  end

  ## Attachments

  # UPLOAD-6 - UPLOAD-10: every attached file is written into the chat's own
  # workspace — the one the Files page shows this chat (FLINK-5), so an upload
  # is where the agent's own commands and the user both look for it
  # (PROJ-12) — in the order it was attached, and the message names the paths.
  # A file that cannot be written is reported and stops the send (UPLOAD-9); a
  # file still on its way is waited for rather than sent away with nothing to
  # point at.
  defp write_uploads(socket, done, in_progress) do
    upload = socket.assigns.uploads.uploads
    root = socket.assigns.links.root

    cond do
      # UPLOAD-2: a file the composer will not take is not one the message
      # carries, so it is not sent with it either — the file's own chip says
      # which bound it broke, and it can be dropped like any other.
      over_bound?(upload) ->
        {:error, "A file over a bound is still attached — drop it to send."}

      # UPLOAD-15: a file still on its way is one the message would name and
      # then have nothing at, so the send waits for it.
      in_progress != [] ->
        {:error,
         "Still uploading: #{length(in_progress)} file(s) are on their way — send again when they are in."}

      true ->
        # UPLOAD-9: the directory is made before any file is taken out of the
        # composer, so a workspace that cannot take them leaves what the user
        # attached where it is.
        case Elia.Uploads.directory(root) do
          {:ok, _dir} ->
            write_each_upload(socket, done, root)

          {:error, reason} ->
            {:error, "Could not save the files: #{:file.format_error(reason)}"}
        end
    end
  end

  # Every file taken out of the composer is written in the order it was attached;
  # the first one that cannot be written stops it.
  defp write_each_upload(socket, done, root) do
    Enum.reduce_while(done, {:ok, []}, fn entry, {:ok, paths} ->
      case write_upload(socket, entry, root) do
        {:ok, path} ->
          {:cont, {:ok, paths ++ [path]}}

        {:error, reason} ->
          {:halt, {:error, upload_error_text(entry.client_name, reason)}}
      end
    end)
  end

  defp write_upload(socket, entry, root) do
    consume_uploaded_entry(socket, entry, fn %{path: tmp} ->
      # `consume_uploaded_entry/3` unwraps the callback's `{:ok, value}`, so the
      # result is wrapped twice: what comes back is the `{:ok, path}` or
      # `{:error, reason}` the caller reads.
      result =
        with {:ok, content} <- File.read(tmp),
             do: Elia.Uploads.write(root, entry.client_name, content)

      {:ok, result}
    end)
  end

  defp upload_error_text(name, reason),
    do: "Could not save #{name}: #{:file.format_error(reason)}"

  # UPLOAD-5, UPLOAD-10, UPLOAD-11, UI-23: sending what the composer holds — the
  # text and the paths of the files just written — and clearing it.
  defp send_message(socket, text, attachments) do
    case Agent.send_message(socket.assigns.session_id, text, attachments) do
      :ok -> {:noreply, socket |> assign(upload_error: nil) |> push_event("chat:clear", %{})}
      {:error, _reason} -> {:noreply, socket}
    end
  end

  # UPLOAD-2, UPLOAD-9: what the composer says about a file it will not take —
  # the bound it broke (UPLOAD-2, on the file's own chip) or why it could not be
  # written (UPLOAD-9) — and, in the line above the input, a message the upload
  # itself carries plus anything a send has to say.
  defp upload_error(upload, message) do
    case Enum.map(upload_errors(upload), &bound_text/1) ++ List.wrap(message) do
      [] -> nil
      errors -> Enum.join(errors, "; ")
    end
  end

  # UPLOAD-2: a file over a bound is not one the message carries — it is the
  # file's own line saying which bound it broke, in place of how far it is.
  defp refused_text(upload, entry) do
    upload
    |> upload_errors(entry)
    |> Enum.map_join("; ", &bound_text/1)
  end

  defp bound_text(:too_many_files), do: "a message takes at most #{@max_upload_files} files"

  defp bound_text(:too_large),
    do: "a file may be at most #{div(@max_upload_bytes, 1024 * 1024)} MB"

  defp bound_text(reason), do: to_string(reason)

  # UPLOAD-2: one file over a bound is enough to hold the message back: it is
  # not something the message carries, so it is not sent with it either.
  defp over_bound?(upload) do
    upload_errors(upload) != [] or Enum.any?(entries(upload), &(not &1.valid?))
  end

  defp entries(%{entries: entries}), do: entries
  defp entries(_upload), do: []

  @impl true
  # PROJ-24: the context follows the chat's project, so a reload re-resolves
  # that project's skills (the broadcast carries Elia's own).
  def handle_info({:skills_reloaded, skills}, socket) do
    {skills, instructions} = project_skills(socket.assigns.project, skills)

    socket
    |> assign(skills: skills)
    |> put_context(
      Context.put_skills(
        socket.assigns.context,
        skills,
        instructions,
        Elia.Secrets.names(socket.assigns.project)
      )
    )
    |> noreply()
  end

  def handle_info({:agent, _id, event}, socket), do: {:noreply, apply_event(event, socket)}

  # SESS-19, UI-49: another chat's status changed. This page shows another chat
  # as its row in the sidebar and nothing else, and that row is the list's own
  # (`EliaWeb.ChatList`'s hook, which runs before this clause) — a task chat is
  # an ordinary chat, and its own page is where its transcript is.
  def handle_info({:chat_status, _id, _status}, socket), do: {:noreply, socket}

  # SESS-48, ACTIVE-7: a chat was deleted. This page draws the chat list's own
  # rows (`EliaWeb.ChatList`'s hook) and the header's control is its own
  # (`EliaWeb.ActiveChats`), so there is nothing here to do with it.
  def handle_info({:chat_deleted, _id}, socket), do: {:noreply, socket}

  # UI-111, TERM-41: a chat's terminal started running or ended. This page draws
  # the chat list's own rows (`EliaWeb.ChatList`'s hook, which runs before this
  # clause), so there is nothing here to do with it.
  def handle_info({:chat_terminal, _id, _running?}, socket), do: {:noreply, socket}

  # ISOL-41, UI-115: a chat's jail was turned off or on. This page draws the chat
  # list's own rows (`EliaWeb.ChatList`'s hook, which runs before this clause),
  # so there is nothing here to do with it.
  def handle_info({:chat_jail, _id, _on?}, socket), do: {:noreply, socket}

  # Keeps the transcript's item times current (MSGAT-6), by sending again the
  # items whose text has moved on. The chat list has its own clock, wherever it
  # is shown (`EliaWeb.ChatList`, UI-34, UI-92).
  def handle_info(:tick_now, socket) do
    Process.send_after(self(), :tick_now, 60_000)
    now = DateTime.utc_now()

    {:noreply, socket |> refresh_item_times(socket.assigns.now, now) |> assign(now: now)}
  end

  # UI-62: while a turn runs, refresh the compact view's "working on" summary
  # about once a second, so it lags the step by no more than a second. The timer
  # reschedules itself only while the turn runs, so an idle chat is left alone.
  def handle_info(:tick_work_summary, socket) do
    if socket.assigns.status == :running do
      Process.send_after(self(), :tick_work_summary, 1_000)
      {:noreply, refresh_work_summary(socket)}
    else
      {:noreply, assign(socket, work_ticking: false)}
    end
  end

  # PROJ-24: a skills reload carries Elia's own skills; a chat in another project
  # re-resolves that project's skills instead.
  defp project_skills(%{harness?: true} = project, broadcast_skills),
    do: {broadcast_skills, Elia.Skills.project_instructions(project.folder)}

  defp project_skills(project, _broadcast_skills) do
    {skills, _errors} = Elia.Skills.for_project(project)
    {skills, Elia.Skills.project_instructions(project.folder)}
  end

  # The estimate is folded in per change, never rebuilt on render (CTX-8).
  defp put_context(socket, context) do
    assign(socket, context: context, context_breakdown: Context.breakdown(context))
  end

  # COMPACT-2, COMPACT-26: the request view and the estimate over it. The loop
  # and this page derive the view with the same function, so the transcript's
  # annotations and the estimate can never disagree with what the model was sent.
  # `usage` calibrates the total (CTX-10); nil clears the adjustment.
  defp derive_view(socket, messages, compaction, usage \\ nil) do
    %{project: project, skills: skills} = socket.assigns
    view = Compaction.view(messages, compaction)

    context =
      Context.new(
        view.messages,
        skills,
        Elia.Skills.project_instructions(project.folder),
        Elia.Secrets.names(project)
      )
      |> Context.calibrate(usage)

    socket
    |> assign(
      messages: messages,
      compaction: compaction,
      view: view,
      context_elided: view.elided
    )
    |> put_context(context)
  end

  # UI-60, UI-61: rebuilding the stream is what changes which items render, since
  # a stream only diffs inserts (docs/agents/phoenix-liveview.md). So switching
  # views reloads the transcript, which then omits (or restores) the tool calls
  # and reasoning.
  defp set_compact_view(socket, on) do
    if on == socket.assigns.compact_view do
      socket
    else
      socket
      |> assign(compact_view: on)
      |> load_messages(socket.assigns.messages)
    end
  end

  # UI-6, UI-63: the list and this chat's page title, re-read from the store.
  # The chats are listed again with it, so the list's interrupted markers
  # (UI-72, STORE-31) are as fresh as the list itself; the page size it has
  # loaded is kept (UI-85).
  defp refresh_listed(socket) do
    socket
    |> ChatList.refresh()
    |> assign(
      # STORE-33, TITLE-1: the chat's own title when it has one, else the
      # derivation from its first user message (STORE-7).
      page_title: Elia.Store.chat_title(socket.assigns.session_id)
    )
  end

  # TITLE-1: the title a snapshot carries (SESS-7) when the chat has one of its
  # own, else the derivation from its first user message (STORE-7).
  defp chat_title(%{title: title}) when is_binary(title) and title != "", do: title

  defp chat_title(%{messages: messages}), do: Elia.Store.title(messages)

  defp apply_event({:message, %Message{} = message}, socket) do
    socket =
      if message.role == :assistant,
        do: assign(socket, draft: "", draft_reasoning: ""),
        else: socket

    messages = socket.assigns.messages ++ [message]
    index = length(messages) - 1
    status = Compaction.status(message, index, socket.assigns.compaction)

    socket
    |> assign(messages: messages)
    |> fold_message(message, status)
    |> insert_message(message, index, status)
  end

  # SESS-6, ISOL-15, ISOL-17: the jail a call the user is deciding on will run
  # under — its step's, sent with the calls put to them. The call keeps it, so
  # its prompt says the same however it is drawn.
  defp apply_event({:awaiting_jail, call_id, jail}, socket) do
    socket = assign(socket, awaiting_jail: Map.put(socket.assigns.awaiting_jail, call_id, jail))

    case socket.assigns.calls do
      %{^call_id => call} -> put_call(socket, Map.put(call, :jail, jail))
      _ -> socket
    end
  end

  # CSET-8, UI-67, SESS-41: the chat's per-chat settings have one event, and this
  # page shows two things of them — the model, in its settings link, and the jail
  # warning beside it (CSET-9). What a selection change redraws and nothing else
  # is the label; auto-approval has no control here at all (APPR-8 is set on the
  # chat settings page, CSET-5), and neither do the turn's limits (LIMIT-6).
  defp apply_event({:settings, settings}, socket) do
    socket
    |> assign(
      selection: LLM.selection(settings.model),
      jail: settings.jail
    )
    |> assign(context_window: LLM.context_window(settings.model))
  end

  # TITLE-4, UI-74: the model named this chat. Its page title and its row in the
  # list follow at once, without waiting for the turn to end (UI-6); every other
  # row follows the list, which is read again here.
  defp apply_event({:title, title}, socket) do
    socket
    |> assign(page_title: title)
    |> ChatList.refresh()
  end

  # DONE-5, DONE-9, UI-79, UI-80: the chat's done flag changed — this page's
  # control, another tab, or the model's `mark_done` (DONE-6), and a message that
  # continues a done chat reopens it (SESS-36). The control and the sidebar's
  # icon for this chat follow at once; the row's own status comes from the list,
  # which is read again here.
  defp apply_event({:done, on?}, socket) do
    socket |> assign(done: on?) |> refresh_listed()
  end

  defp apply_event({:usage, usage}, socket) do
    socket
    |> assign(last_usage: usage)
    |> put_context(Context.calibrate(socket.assigns.context, usage))
  end

  # COMPACT-25: the request view changed, so the transcript's annotations, the
  # summary notice and the estimate over the view are derived again. COMPACT-27:
  # the CTX-10 adjustment (which calibrated the old view) is dropped with it.
  defp apply_event({:compaction, compaction}, socket) do
    socket
    |> derive_view(socket.assigns.messages, Compaction.from_map(compaction))
    |> load_messages(socket.assigns.messages)
  end

  defp apply_event({:delta, :text, text}, socket) do
    # Progress notes before a text block are superseded by the answer.
    assign(socket, draft: socket.assigns.draft <> text, activity: :writing)
  end

  defp apply_event({:delta, :reasoning, text}, socket) do
    assign(socket, draft_reasoning: socket.assigns.draft_reasoning <> text, activity: :thinking)
  end

  defp apply_event({:status, status}, socket) do
    previous = socket.assigns.status
    socket = assign(socket, status: status)
    # UI-57: the banner follows the status; the message arrives with {:paused, …}.
    socket = if status == :paused, do: socket, else: assign(socket, pause: nil)

    # UI-6, UI-63: a turn's start and end both refresh the sidebar and the page
    # title, so a chat that was just started shows its first message as its
    # title without waiting for the turn to end.
    socket = if status in [:running, :idle], do: refresh_listed(socket), else: socket

    socket = if status == :idle, do: assign(socket, draft: "", draft_reasoning: ""), else: socket

    # UI-62: a fresh turn starts from no step; every other status change keeps
    # the step and recomputes the compact view's summary from it.
    socket =
      if status == :running and previous in [:idle, :paused],
        do: assign(socket, activity: nil),
        else: socket

    socket
    |> assign(work_summary: work_summary_for(status, socket))
    |> start_work_ticker()
  end

  # UI-57, SESS-27: the turn paused at a limit.
  defp apply_event({:paused, message}, socket), do: assign(socket, pause: message)

  defp apply_event({:tool_status, call_id, status}, socket) do
    socket =
      socket
      |> assign(tool_status: Map.put(socket.assigns.tool_status, call_id, status))
      |> track_activity(call_id, status)

    case socket.assigns.calls do
      %{^call_id => call} ->
        put_call(socket, with_call_jail(socket, call_id, %{call | status: status}))

      _ ->
        socket
    end
  end

  # UI-9: the loop's own notices are rows of their own. An error event is not:
  # the session writes the stop into the transcript first (STOP-1), and that
  # message is the row, so a stop reads once (UI-82, STOP-4).
  defp apply_event({:notice, text}, socket) do
    item = %{
      id: "notice-#{System.unique_integer([:positive])}",
      kind: :notice,
      text: text,
      at: DateTime.utc_now()
    }

    put_item(socket, item)
  end

  defp apply_event({:error, _text}, socket), do: socket

  # RETRY-3, UI-86: the model call failed transiently and is being tried
  # again, so the attempt that failed is dropped — its drafts go with it,
  # since the answer starts over — and the wait is a notice row. Nothing is
  # written to the transcript and the turn keeps running.
  defp apply_event({:retry, info}, socket) do
    socket = assign(socket, draft: "", draft_reasoning: "", activity: nil)

    item = %{
      id: "notice-#{System.unique_integer([:positive])}",
      kind: :notice,
      text: info.text,
      at: DateTime.utc_now()
    }

    put_item(socket, item)
  end

  defp apply_event({:reset, messages}, socket) do
    socket
    |> assign(last_usage: nil)
    |> derive_view(messages, socket.assigns.compaction)
    |> load_messages(messages)
  end

  # A message that arrives while the chat is compacted may itself be cut (a huge
  # user message, COMPACT-11), in which case the estimate is rebuilt from the
  # view; otherwise it is folded in, as before (CTX-8).
  defp fold_message(socket, message, %{status: :sent}) do
    put_context(socket, Context.add(socket.assigns.context, message))
  end

  defp fold_message(socket, _message, _status) do
    derive_view(socket, socket.assigns.messages, socket.assigns.compaction)
  end

  ## Task header (UI-48)

  # UI-48, EAPI-17: the task metadata the header is about — a sub-task's, which
  # is the one that names the chat that started it. A chat the operator started
  # is an ordinary chat of the user's: its marker is a saved field of its own
  # (EAPI-14, STORE-56) and its task metadata is empty, so it has no header —
  # and rendering one for metadata with no parent read a key it does not have.
  defp task(%{parent_id: _} = task_meta), do: task_meta
  defp task(_task_meta), do: nil

  defp parent_title(%{parent_id: parent_id}), do: Elia.Store.chat_title(parent_id)

  defp parent_title(_task), do: nil

  ## Transcript items

  # UI-62: the current step of the turn — the tool that is running, the one
  # waiting for the user, a reply being written, or the model thinking — kept as
  # the turn's events arrive, so the compact view's summary can name it.
  defp track_activity(socket, call_id, status)
       when status in [:running, :awaiting_approval, :awaiting_input] do
    case socket.assigns.calls do
      %{^call_id => call} ->
        kind = if status in [:awaiting_approval, :awaiting_input], do: :awaiting, else: :tool
        assign(socket, activity: {kind, call})

      _ ->
        socket
    end
  end

  defp track_activity(socket, _call_id, _status), do: socket

  defp current_activity(socket), do: socket.assigns.activity || running_call(socket)

  # A fallback for a page that connects mid-turn (SESS-7): the call that is
  # running or already waiting for the user names the step.
  defp running_call(socket) do
    Enum.find_value(socket.assigns.calls, fn
      {_id, %{status: status} = call} when status in [:awaiting_approval, :awaiting_input] ->
        {:awaiting, call}

      {_id, %{status: :running} = call} ->
        {:tool, call}

      _ ->
        nil
    end)
  end

  defp refresh_work_summary(socket),
    do: assign(socket, work_summary: work_summary_for(socket.assigns.status, socket))

  # UI-62: starts the one-second summary timer, once, whenever a turn is running.
  # It stops itself (and clears the flag) as soon as the turn is no longer
  # running, so nothing ticks for an idle chat.
  defp start_work_ticker(socket) do
    cond do
      socket.assigns.status != :running ->
        socket

      socket.assigns.work_ticking ->
        socket

      true ->
        Process.send_after(self(), :tick_work_summary, 1_000)
        assign(socket, work_ticking: true)
    end
  end

  defp work_summary_for(status, socket)
       when status in [:running, :awaiting_approval, :awaiting_input],
       do: work_summary(current_activity(socket))

  defp work_summary_for(_status, _socket), do: nil

  # UI-62: one sentence naming the current step.
  defp work_summary(nil), do: "Working."
  defp work_summary(:thinking), do: "Thinking."
  defp work_summary(:writing), do: "Writing a reply."

  defp work_summary({:tool, call}) do
    {ing, _verb, object} = step(call)
    "#{ing} #{object}."
  end

  # ASK-10: a question is not something the agent is doing, it is something it
  # wants from the user.
  defp work_summary({:awaiting, %{name: "ask_user"}}), do: "Waiting for your answer."
  defp work_summary({:awaiting, %{name: "request_network_host"}}), do: "Waiting for your answer."

  defp work_summary({:awaiting, call}) do
    {_ing, verb, object} = step(call)
    "Waiting for your approval to #{verb} #{object}."
  end

  defp step(%{name: "shell", input: %{"command" => command}}),
    do: {"Running", "run", "`#{short(command)}`"}

  defp step(%{name: "spawn_task", input: %{"title" => title}}) when is_binary(title),
    do: {"Starting", "start", "the sub-task “#{short(title)}”"}

  defp step(%{name: "set_title", input: %{"title" => title}}) when is_binary(title),
    do: {"Naming", "name", "the chat “#{short(title)}”"}

  defp step(%{name: name}), do: {"Using", "use", name}

  defp short(text, max \\ 60) do
    text = text |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim()
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  @sent %{status: :sent, blocks: %{}, elided: 0, pinned: false}

  defp load_messages(socket, messages) do
    view = Compaction.view(messages, socket.assigns.compaction)
    count = length(messages)

    socket =
      socket
      |> assign(calls: %{}, view: view, context_elided: view.elided, timed_items: %{})
      |> stream(:items, [], reset: true)

    socket =
      messages
      |> Enum.with_index()
      |> Enum.reduce(socket, fn {message, index}, socket ->
        socket
        |> maybe_summary_notice(index, count)
        |> insert_message(message, index, Map.get(view.statuses, index, @sent))
      end)

    # A summary covering every message of the chat has no message to sit before.
    maybe_summary_notice(socket, count, count)
  end

  # COMPACT-19, COMPACT-25: the summary renders as a notice at the boundary of
  # the region it covers, so the user sees the compression in place.
  defp maybe_summary_notice(socket, index, count) do
    with %Compaction{summary: summary, folded: folded} <- socket.assigns.compaction,
         true <- is_binary(summary) and String.trim(summary) != "",
         true <- index == folded or (index == count and folded >= count) do
      put_item(socket, %{
        id: "compaction-summary",
        kind: :summary,
        text: summary
      })
    else
      _ -> socket
    end
  end

  # UI-73, UI-81, UI-82: the harness messages that report why a turn isn't
  # running, told apart by the marker each carries.
  defp stop_reported?(meta) do
    Enum.any?([:interrupted, :limit, :stopped], &Map.get(meta, &1))
  end

  defp insert_message(
         socket,
         %Message{role: :user, meta: %{harness: true}} = message,
         index,
         status
       ) do
    # UI-9, UI-73, UI-81, UI-82: a harness message reads as a notice, except the
    # ones that report why a turn isn't running: the notice a restart leaves
    # (INTR-3), a pause at a limit (LIMIT-10) and a stop (STOP-1).
    kind = if stop_reported?(message.meta), do: :error, else: :notice

    stream_item(
      socket,
      %{
        id: "m#{index}",
        kind: kind,
        text: Message.text_content(message),
        index: index,
        at: Message.at(message)
      },
      status
    )
  end

  # UPLOAD-12: what the user wrote — UPLOAD-10's line of paths is the harness's
  # own, not theirs — and the files the message carries, which the transcript
  # shows as chips under it.
  defp insert_message(socket, %Message{role: :user} = message, index, status) do
    stream_item(
      socket,
      %{
        id: "m#{index}",
        kind: :user,
        text: Message.user_text(message),
        attachments: Message.attachments(message),
        index: index,
        # FORK-1, FORK-3: the message a fork taken here is taken before, so its
        # text is the fork's own to put in its box.
        fork_index: index,
        at: Message.at(message)
      },
      status
    )
  end

  defp insert_message(socket, %Message{role: :tool, content: results}, index, status) do
    Enum.reduce(results, socket, fn result, socket ->
      case socket.assigns.calls do
        %{} = calls when is_map_key(calls, result.tool_call_id) ->
          call = calls[result.tool_call_id]

          # UI-88, COMPACT-4: a card's call and its result are two messages, and
          # it is the tool message that a pin has to keep, so the card carries
          # that message's index. Its note is the result's too (COMPACT-25),
          # rather than the assistant message's the call was annotated with.
          call = %{
            call
            | result_index: index,
              pin_index: index,
              pinned: Compaction.pinned?(socket.assigns.compaction, index),
              request_status: status.status,
              block_status: Map.get(status.blocks, 0),
              elided: status.elided
          }

          # VISION-16: the picture the call looked at rides on its own result,
          # as the pair of snapshots does (SNAP-7), so the card renders it from a
          # call just made and from the saved chat alike.
          put_call(
            socket,
            call
            |> Map.put(:output, result.content)
            |> Map.put(:is_error, result.is_error)
            |> Map.put(:snapshot, Map.get(result, :snapshot))
            |> Map.put(:image, Images.looked_at(result))
            |> Map.put(:status, :done)
          )

        _ ->
          socket
      end
    end)
  end

  defp insert_message(
         socket,
         %Message{role: :assistant, content: content} = message,
         index,
         status
       ) do
    # FORK-1: one control per message, so it goes on the last of the message's
    # text blocks — a reply written in several of them is one message a fork is
    # taken at.
    fork_at = last_text_block(content)

    content
    |> Enum.with_index()
    |> Enum.reduce(socket, fn
      {%{type: :text, text: text}, i}, socket when text != "" ->
        stream_item(
          socket,
          %{
            id: "m#{index}-#{i}",
            kind: :assistant,
            text: text,
            index: index,
            block: i,
            # FORK-1, FORK-3: a fork taken here copies the conversation through
            # this reply and leaves the fork's box empty.
            fork_index: if(i == fork_at, do: index),
            at: Message.at(message)
          },
          status,
          i
        )

      {%{type: :reasoning, text: text}, i}, socket when text != "" ->
        stream_item(
          socket,
          %{
            id: "m#{index}-#{i}",
            kind: :reasoning,
            text: text,
            index: index,
            block: i,
            at: Message.at(message)
          },
          status,
          i
        )

      {%{type: :tool_call} = call, i}, socket ->
        item =
          annotate(
            %{
              id: "call-#{call.id}",
              kind: :tool,
              call_id: call.id,
              name: call.name,
              input: call.input,
              index: index,
              result_index: nil,
              status: Map.get(socket.assigns.tool_status, call.id, :pending),
              # ISOL-17: this call's own jail, where the session has said it —
              # its prompt reads that rather than the setting of the moment.
              jail: Map.get(socket.assigns.awaiting_jail, call.id),
              output: nil,
              is_error: false,
              snapshot: nil,
              at: Message.at(message)
            },
            status,
            i,
            socket.assigns.compaction
          )

        put_call(socket, item)

      _other, socket ->
        socket
    end)
  end

  defp stream_item(socket, item, status, block \\ nil) do
    if visible?(socket.assigns.compact_view, item) do
      put_item(socket, annotate(item, status, block, socket.assigns.compaction))
    else
      socket
    end
  end

  # MSGAT-6: an item that carries a stamp is kept by id, so the tick can send it
  # again once its relative text has moved on; every later version of it —
  # a card that gained its output, say — replaces what is kept here, so the tick
  # never puts an older item back.
  defp put_item(socket, item) do
    socket
    |> track_item(item)
    |> stream_insert(:items, item)
  end

  defp track_item(socket, item) do
    if Map.get(item, :at) || Map.has_key?(socket.assigns.timed_items, item.id),
      do: assign(socket, timed_items: Map.put(socket.assigns.timed_items, item.id, item)),
      else: socket
  end

  # MSGAT-6, UI-34: an item whose relative text has changed since the page last
  # rendered is sent again, so the transcript keeps up with the clock; an item
  # whose text reads the same is left alone.
  defp refresh_item_times(socket, was, now) do
    Enum.reduce(socket.assigns.timed_items, socket, fn {_id, item}, socket ->
      case Map.get(item, :at) do
        %DateTime{} = at -> refresh_item_time(socket, item, at, was, now)
        _none -> socket
      end
    end)
  end

  defp refresh_item_time(socket, item, at, was, now) do
    if EliaWeb.TimeAgo.format(at, was) == EliaWeb.TimeAgo.format(at, now),
      do: socket,
      else: put_item(socket, item)
  end

  # UI-61: the compact view keeps the direct messages and hides tool calls and
  # reasoning, both when the transcript loads and as items arrive. A question
  # card stays: it is addressed to the user, not a detail of the agent's work
  # (UI-75, ASK-10).
  defp visible?(_compact, %{kind: :tool, name: "ask_user"}), do: true
  defp visible?(_compact, %{kind: :tool, name: "request_network_host"}), do: true
  defp visible?(compact, %{kind: kind}) when kind in [:tool, :reasoning], do: not compact

  # UPLOAD-13, UI-90: once its tool calls and reasoning are hidden an item with
  # no text of its own renders nothing, so the compact view leaves it out rather
  # than showing a row that is only its time — except a message that carries
  # files, which is not empty: it shows its chips (UPLOAD-12).
  defp visible?(true, %{kind: kind} = item)
       when kind in [:user, :assistant, :notice, :error, :summary],
       do: text?(item) or Map.get(item, :attachments, []) != []

  defp visible?(_compact, _item), do: true

  defp text?(item), do: String.trim(Map.get(item, :text) || "") != ""

  # COMPACT-25: every item carries its request-view status, so the UI never
  # implies the model saw something it did not. UI-88: it carries its pin state
  # too, so an item compaction hid offers the button that brings it back.
  defp annotate(item, status, block, state) do
    block = block || Map.get(item, :block)
    target = pin_target(item)

    Map.merge(item, %{
      request_status: status[:status] || :sent,
      block_status: Map.get(status[:blocks] || %{}, block),
      elided: status[:elided] || 0,
      pin_index: target,
      pinned: target != nil and Compaction.pinned?(state, target)
    })
  end

  # UI-88, COMPACT-4: a pin keeps a whole message. For a tool card that is the
  # tool message carrying its result (the call itself is a different message,
  # and its input is never elided, COMPACT-15); a card whose result has not
  # arrived yet has no message of its own to pin.
  defp pin_target(%{kind: :tool} = item), do: Map.get(item, :result_index)
  defp pin_target(item), do: Map.get(item, :index)

  defp put_call(socket, call) do
    socket = assign(socket, calls: Map.put(socket.assigns.calls, call.call_id, call))
    # UI-61: the card is still tracked in `calls`, but a compact view doesn't
    # render it.
    if visible?(socket.assigns.compact_view, call),
      do: put_item(socket, call),
      else: socket
  end
end
