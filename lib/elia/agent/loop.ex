defmodule Elia.Agent.Loop do
  @moduledoc """
  The agentic loop: call the model, run requested tools, feed results back,
  repeat until the model stops asking for tools. A turn that keeps making the
  same call and keeps getting the same answer back is standing still (LOOP-24,
  LOOP-25), which is a limit like the step count, the clock and the token budget
  (LOOP-3, LOOP-20, LOOP-22). When it stops, the turn is done: nothing is
  verified and nothing is rolled back (`specs/verification.md`).

  Runs inside a task owned by `Elia.Agent.Session` — and ends when that session
  does (SESS-45) — and reports to it with plain messages:

    * `{:loop_event, event}` - streaming `t:Elia.LLM.Provider.event/0`s
    * `{:loop_append, message}` - a message to append to the history
    * `{:loop_tool_status, call_id, status}` - `:running` or `:done`
    * `{:loop_await_approval, task_pid, calls}` - each call with the approval
      it carries (APPR-1), to reply to with
      `{:approval_decisions, %{call_id => :approve | :deny}}`
    * `{:loop_await_input, task_pid, calls}` - a tool that asks the user
      (LOOP-21); reply with `{:input_answers, %{call_id => answer}}
    * `{:loop_compaction, state}` - the compaction state advanced mid-turn,
      after the ladder elided more of the cold prefix (COMPACT-29)
    * `{:loop_retry, info}` - the step's model call failed transiently and is
      being tried again after a wait (RETRY-1, RETRY-3)
    * `{:loop_step_timing, record}` - the measurements of a finished step, for
      the session to record beside the chat (TIME-1, TIME-2)

  The loop is given the chat's **full** history and keeps it growing as the turn
  runs; the messages it *sends* are the request view of that history under the
  chat's compaction state, derived again at every step (COMPACT-2, COMPACT-5,
  COMPACT-29), so the view can shrink while the history does not.

  Options: `:session_id`, `:turn_id`, `:turn_started_at` (the chat's turn as it
  started, STORE-30: both go into a step's timing record, TIME-2), `:skills` (a
  fixed skill list, or a function returning one, instead of the project's),
  `:max_steps` (default 300),
  `:pause_on_limit` (a limit pauses the turn for the user instead of ending it,
  LOOP-19), `:budget_ms` (a wall-clock budget, LOOP-20), `:token_budget` (a
  token budget for the turn, LOOP-22, LIMIT-12), `:step_retry` (the waits before
  each retry of a failed model call, RETRY-4), `:llm` (extra request
  fields), `:project` (the chat's project),
  `:workspace` (the chat's workspace root: its own git
  worktree in Elia's own project, DEPLOY-1, else the project's folder, PROJ-12),
  `:jail` (the chat's jail setting for the tool context, ISOL-15) and, for the
  mid-turn pass, `:compaction` (the chat's
  `t:Elia.LLM.Compaction.t/0`, `nil` to send the history as it is),
  `:compaction_trigger`, `:compaction_target` and `:compaction_overhead`.
  """

  alias Elia.LLM.{Compaction, Context, Images, Message}
  alias Elia.Tool

  @max_steps 300

  @doc """
  The step limit a turn runs with when its chat sets none of its own (LOOP-16,
  LIMIT-1): the chat's own step limit replaces it (LIMIT-3), and a report of the
  chat's settings names it (CSET-16).
  """
  @spec default_max_steps() :: pos_integer()
  def default_max_steps, do: @max_steps

  # LOOP-25: how many times one repeated call may return the identical result
  # before the turn is standing still.
  @standing_still 4

  # LOOP-27: the nudge an answer that carries neither text nor a tool call
  # gets, once in a turn (LOOP-28). It goes into the history as a harness
  # message, so the model is asked again with it in the request rather than
  # the same request twice.
  @empty_nudge "You answered with no text and no tool call. Say what you found, or call a tool."

  # RETRY-4: the waits before each retry of a model call that failed
  # transiently, unless the turn's option or `config :elia, :step_retry` says
  # otherwise. Its length is how many retries a step gets.
  @default_retry_delays [15_000, 30_000, 60_000]

  @type limit ::
          {:steps, pos_integer()}
          | {:time, non_neg_integer()}
          | {:tokens, non_neg_integer()}
          | {:repetition, binary(), pos_integer()}

  @type result :: :done | :refused | :empty | {:limit, limit()} | {:error, term()}

  @spec run(pid(), [Message.t()], keyword()) :: result()
  def run(session, history, opts \\ []) do
    # SESS-45: the loop belongs to its session, so the session's death ends it —
    # the other direction from the stop (SESS-8), which kills the loop from the
    # session's side.
    own(session)

    step(context(session, opts), history, 1)
  end

  @doc """
  Runs the calls a step was waiting on when the app stopped and carries the turn
  on from there (RESUME-9, RESUME-11): the calls go to the user again, with the
  approval and the questions they carry (APPR-1, LOOP-21), and the results of
  what they decide are the results of the calls the restart cut off — appended to
  `history` as the step that made them would have appended them. The loop then
  runs its next step over `history` and that result.

  Nothing is asked of the model before the user has decided: the step that made
  these calls already has its answer. The options are `run/3`'s.
  """
  @spec resume(pid(), [Message.t()], [Message.block()], keyword()) :: result()
  def resume(session, history, calls, opts \\ []) do
    # SESS-45: as for a loop a turn starts, the session's death ends this one.
    own(session)

    ctx = context(session, opts)

    # LOOP-1, PROJ-15: the skills and their tools are resolved now, as a step
    # resolves them, so a reloaded skill's tool is the one that runs.
    skills = Elia.Skills.resolve(ctx.skills, ctx.project)
    tools = Map.new(Elia.Skills.tools(skills), &{&1.name, &1})

    # WD-10: the working directory every call of this step resolves against, read
    # as a step reads it, and ISOL-15: the chat's jail setting, read where the
    # working directory is, so a switch the user flipped while this turn ran
    # reaches the calls after it — the calls a step resumes with included.
    ctx = %{ctx | tool_ctx: Map.put(ctx.tool_ctx, :cwd, step_cwd(ctx))}
    ctx = %{ctx | tool_ctx: Map.put(ctx.tool_ctx, :jail, step_jail(ctx))}

    # LOOP-10, LOOP-21, TIME-3: the calls run as a step's do — the ones the user
    # decides on first, then the questions, then the tools themselves.
    {results, waits} = run_tools(ctx, tools, calls, nil)
    {results, ctx} = note_repeats(ctx, calls, results)
    tool_message = %Message{role: :tool, content: results}

    append(ctx, tool_message)

    # LOOP-19, RESUME-11: the step carries on with the count started over, as a
    # turn a pause released does. LOOP-20: what it waited for the user doesn't
    # count against the turn's wall-clock budget, as for a step the loop ran.
    step(
      %{ctx | approved_ms: ctx.approved_ms + waits.approval_ms + waits.answer_ms},
      history ++ [tool_message],
      1
    )
  end

  # The context a loop runs with, from its options: what a turn's first step and
  # the step a restored wait carries on from both need (RESUME-9, RESUME-10).
  defp context(session, opts) do
    workspace = Keyword.get(opts, :workspace, Elia.Workspace.root())
    project = Keyword.get(opts, :project)

    %{
      session: session,
      # TIME-2: what identifies the turn a step's record belongs to.
      turn_id: opts[:turn_id],
      turn_started_at: opts[:turn_started_at],
      skills: Keyword.get(opts, :skills),
      max_steps: Keyword.get(opts, :max_steps, default_max_steps()),
      # LOOP-19, LOOP-20, LOOP-22: whether a limit pauses the turn, the
      # wall-clock budget it is measured against, and the token budget.
      pause_on_limit: Keyword.get(opts, :pause_on_limit, false),
      budget_ms: Keyword.get(opts, :budget_ms),
      token_budget: Keyword.get(opts, :token_budget),
      started_ms: now_ms(),
      approved_ms: 0,
      # LOOP-22, LIMIT-12: the tokens the provider has reported for this turn so
      # far — what its steps cost, input and output together.
      tokens: 0,
      # LOOP-24, LOOP-25: the repeated calls this turn has made, by their name
      # and input, with the last result each returned and how many times in a row
      # it has returned it.
      repeats: %{},
      # LOOP-27, LOOP-28: whether this turn has already nudged an answer that
      # carried neither text nor a tool call. It is set once in a turn, so a
      # model that keeps answering with nothing costs one extra request and
      # not a loop of them.
      nudged: false,
      # RETRY-1, RETRY-4: the waits before each retry of a failed model call;
      # [] retries nothing.
      retry_delays: retry_delays(Keyword.get(opts, :step_retry)),
      # COMPACT-29: the chat's compaction state and the trigger, target and
      # overhead of the mid-turn pass (COMPACT-6, COMPACT-8, CTX-1).
      compaction: Keyword.get(opts, :compaction),
      compaction_trigger: Keyword.get(opts, :compaction_trigger),
      compaction_target: Keyword.get(opts, :compaction_target),
      compaction_overhead: Keyword.get(opts, :compaction_overhead, 0),
      workspace: workspace,
      project: project,
      tool_ctx: %{
        session_id: opts[:session_id],
        turn_id: opts[:turn_id],
        workspace: workspace,
        # WD-1: the chat's working directory, refreshed at the start of every
        # step (WD-10), so every call of one step resolves a relative path
        # against the same directory.
        cwd: Keyword.get(opts, :cwd),
        project: project,
        # ISOL-15: the chat's jail setting, so a tool jails its call according
        # to the chat it runs in; nil (no chat) means the default, which is on.
        jail: opts[:jail],
        # ISOL-34, PROJ-60: the directories the chat's project names, which a
        # jailed call binds beside the workspace — the shell tool and a folder
        # skill's script read this key, so it has to be carried here and not
        # only in the loop opts.
        jail_dirs: opts[:jail_dirs],
        # NET-1, NET-28: the chat's network setting as its turn began — its mode
        # and the entries its project's allowlist names — so a command or a
        # terminal is limited by what the chat it runs in allows.
        network: opts[:network],
        # VISION-4, VISION-7, VISION-13: whether this turn's model accepts
        # images, so a look at one is refused where it accepts none.
        vision: Keyword.get(opts, :llm, %{})[:vision] == true,
        loop_opts: opts
      },
      llm_opts: Keyword.get(opts, :llm, %{})
    }
  end

  # LOOP-3, LOOP-19, LOOP-20, LOOP-22, LOOP-25: the limits are checked at the
  # start of every step — the step that made the fourth identical result has
  # finished by then (LOOP-25).
  defp step(ctx, history, step) do
    cond do
      step > ctx.max_steps -> limit(ctx, history, {:steps, ctx.max_steps})
      over_budget?(ctx) -> limit(ctx, history, {:time, ctx.budget_ms})
      over_tokens?(ctx) -> limit(ctx, history, {:tokens, ctx.token_budget})
      true -> check_standing_still(ctx, history, step)
    end
  end

  # LOOP-25: a repeated call whose identical result has come back four times
  # means the turn stands still.
  defp check_standing_still(ctx, history, step) do
    case standing_still(ctx) do
      nil -> run_step(ctx, history, step)
      limit -> limit(ctx, history, limit)
    end
  end

  # LOOP-19: a limit pauses the turn when the option says so, else ends it. The
  # loop reports which limit it was, and the session says so (STOP-1, STOP-2).
  defp limit(%{pause_on_limit: true} = ctx, history, limit), do: pause(ctx, history, limit)
  defp limit(_ctx, _history, limit), do: {:limit, limit}

  # LOOP-19: ask the session to pause the turn and wait for the user's decision.
  # A resume starts the step count, the wall-clock budget, the token total and
  # the count of a repeated call (LOOP-20, LOOP-22, LOOP-25) over.
  defp pause(ctx, history, limit) do
    send(ctx.session, {:loop_pause, self(), limit})

    receive do
      {:pause_decision, :continue} ->
        step(
          %{ctx | started_ms: now_ms(), approved_ms: 0, tokens: 0, repeats: %{}},
          history,
          1
        )

      {:pause_decision, :fail} ->
        {:limit, limit}
    end
  end

  # LOOP-25: which repeated call (if any) has returned the identical result
  # enough times in a row for the turn to be standing still — the worst one,
  # when a step made several calls stand still at once.
  defp standing_still(ctx) do
    standing =
      for {{name, _input}, %{count: count}} <- ctx.repeats,
          count >= @standing_still,
          do: {count, name}

    case Enum.sort(standing, :desc) do
      [{count, name} | _] -> {:repetition, name, count}
      [] -> nil
    end
  end

  # LOOP-20: the wall-clock budget, less the time spent waiting for approvals.
  defp over_budget?(%{budget_ms: nil}), do: false
  defp over_budget?(ctx), do: now_ms() - ctx.started_ms - ctx.approved_ms > ctx.budget_ms

  # LOOP-22, LIMIT-12: the turn's token budget, against what the provider has
  # reported for its steps so far. Without a budget the total is not a limit.
  defp over_tokens?(%{token_budget: nil}), do: false
  defp over_tokens?(ctx), do: ctx.tokens > ctx.token_budget

  defp now_ms, do: System.monotonic_time(:millisecond)

  # RETRY-4: the schedule this turn retries on — the `:step_retry` option's
  # `delays_ms` when the loop was given one, else the host's config, else the
  # default.
  defp retry_delays(nil) do
    :elia
    |> Application.get_env(:step_retry, [])
    |> Keyword.get(:delays_ms, @default_retry_delays)
  end

  defp retry_delays(step_retry) when is_list(step_retry),
    do: Keyword.get(step_retry, :delays_ms, @default_retry_delays)

  @doc "A duration in milliseconds as \"30 minutes\" (LOOP-20)."
  @spec minutes(number()) :: binary()
  def minutes(ms) do
    minutes = ms / 60_000

    text =
      if minutes == trunc(minutes), do: "#{trunc(minutes)}", else: "#{Float.round(minutes, 2)}"

    "#{text} #{if minutes == 1, do: "minute", else: "minutes"}"
  end

  defp run_step(ctx, history, step) do
    # Re-read every step so skills reloaded mid-turn are usable right away, and
    # so the chat's project's skills and AGENTS.md apply (LOOP-1, PROJ-15).
    skills = Elia.Skills.resolve(ctx.skills, ctx.project)
    tools = Map.new(Elia.Skills.tools(skills), &{&1.name, &1})

    # WD-10: the chat's working directory is read here, once per step, so a `cd`
    # applies from the next step and every call of this one — they run at the
    # same time (LOOP-10) — resolves against the same directory. ISOL-15 is the
    # same for the chat's jail setting, so a switch the user flips mid-turn
    # reaches the next step's calls, where this step's keep what it began with.
    # No session to ask (a test driving the loop) leaves these as they are.
    ctx = %{ctx | tool_ctx: Map.put(ctx.tool_ctx, :cwd, step_cwd(ctx))}
    ctx = %{ctx | tool_ctx: Map.put(ctx.tool_ctx, :jail, step_jail(ctx))}

    # COMPACT-29: the request view is derived fresh every step, from the full
    # history and the chat's compaction state (COMPACT-2, COMPACT-3), and the
    # ladder may run deeper mid-turn.
    ctx = trim(ctx, history)

    # SECRET-6, SECRET-8: the request is the one place a secret could reach a
    # model, so it is redacted as it is built — the whole of it, whatever a
    # result, a file or a skill put in it — while the history keeps the real
    # text (SECRET-10).
    request =
      Map.merge(ctx.llm_opts, %{
        system:
          Elia.Skills.system_prompt(
            skills,
            Elia.Skills.project_instructions(ctx.workspace),
            Elia.Secrets.names(ctx.project)
          ),
        tools: Enum.map(Map.values(tools), &Map.take(&1, [:name, :description, :input_schema])),
        messages: with_images(ctx, request_messages(ctx, history))
      })
      |> Elia.Secrets.redact(ctx.project)

    ask(ctx, request, history, step, tools, 0, 0)
  end

  # WD-10: the working directory every call of this step resolves against, read
  # from the chat. Without a chat (a test driving the loop) the context's own
  # `cwd` stays as it is.
  defp step_cwd(%{tool_ctx: %{session_id: nil}} = ctx), do: Map.get(ctx.tool_ctx, :cwd)
  defp step_cwd(ctx), do: Elia.Agent.cwd(ctx.tool_ctx.session_id)

  # ISOL-15: the chat's jail setting, read from the chat as the working directory
  # is (WD-10). Without a chat (a test driving the loop) the context's own
  # `jail` stays as it is.
  defp step_jail(%{tool_ctx: %{session_id: nil}} = ctx), do: Map.get(ctx.tool_ctx, :jail)
  defp step_jail(ctx), do: Elia.Agent.jail(ctx.tool_ctx.session_id)

  # RETRY-1, LOOP-23, TIME-1 to TIME-3: the step's model call, measured. A
  # failure the provider marked transient (RETRY-6) is asked again after a wait,
  # until the turn's retry schedule is spent; anything else ends the turn with
  # the error. Nothing from a failed attempt is kept (RETRY-2): the request is
  # the same one, built from the history, and the step count doesn't move. Every
  # request is recorded — `retries` is the attempt's number, `retry_wait_ms` the
  # wait that preceded it (0 for the first).
  defp ask(ctx, request, history, step, tools, retries, retry_wait_ms) do
    timing = %{
      step: step,
      attempt: retries + 1,
      started_at: DateTime.utc_now(),
      retry_wait_ms: retry_wait_ms
    }

    started_ms = now_ms()

    case Elia.LLM.stream(request, &send(ctx.session, {:loop_event, &1})) do
      {:error, %Elia.LLM.Error{transient: true} = error} ->
        elapsed = now_ms() - started_ms

        case Enum.at(ctx.retry_delays, retries) do
          nil ->
            record(ctx, timing, :error, elapsed)
            {:error, exhausted(error, retries)}

          delay ->
            record(ctx, timing, :error, elapsed)
            retry(ctx, request, history, step, tools, retries, delay, error)
        end

      {:error, reason} ->
        record(ctx, timing, :error, now_ms() - started_ms)
        {:error, to_string(reason)}

      # A refusal can cut a tool call off mid-input; never run that turn's tools.
      {:ok, %{stop_reason: :refusal}} ->
        record(ctx, timing, :refused, now_ms() - started_ms)
        :refused

      {:ok, %{message: message, stop_reason: stop_reason, usage: usage}} ->
        model_ms = now_ms() - started_ms
        completed(ctx, message, stop_reason, usage, history, timing, model_ms, tools)
    end
  end

  # What a successful request leaves behind — its usage counted, its message
  # appended (CTX-6, LOOP-22, LIMIT-12) — and what the step does next.
  defp completed(ctx, message, stop_reason, usage, history, timing, model_ms, tools) do
    # The provider's real input count for this request; the session keeps
    # the latest so the context indicator can show it (CTX-6).
    send(ctx.session, {:loop_usage, usage})
    # LOOP-22, LIMIT-12: what this request cost — input and output together —
    # added to the turn's total, which the next step's check is against.
    ctx = %{ctx | tokens: ctx.tokens + (Context.provider_tokens(usage) || 0)}
    append(ctx, message)
    history = history ++ [message]

    case Message.tool_calls(message) do
      [] when stop_reason == :max_tokens ->
        record(ctx, timing, :ok, model_ms, usage)
        {:error, "The response hit the output token limit"}

      [] ->
        record(ctx, timing, :ok, model_ms, usage)
        empty_or_done(ctx, message, history, timing.step)

      calls ->
        {results, waits} = run_tools(ctx, tools, calls, stop_reason)
        {results, ctx} = note_repeats(ctx, calls, results)
        tool_message = %Message{role: :tool, content: results}

        append(ctx, tool_message)

        record(ctx, timing, :ok, model_ms, usage, waits)

        # LOOP-20: time spent waiting for the user's decisions doesn't count
        # against the wall-clock budget.
        step(
          %{ctx | approved_ms: ctx.approved_ms + waits.approval_ms + waits.answer_ms},
          history ++ [tool_message],
          timing.step + 1
        )
    end
  end

  # TIME-1 to TIME-5: the step's record — the identity of what it measured, its
  # wall-clock stamps, its monotonic durations (TIME-3), the calls that ran
  # (TIME-4) and the tokens the provider reported (TIME-5). `timing` is what was
  # measured — the step, its attempt, when it started and the wait that preceded
  # it — and `waits` is `run_tools/4`'s report of a step with tools; a step
  # without them has none.
  defp record(ctx, timing, outcome, model_ms, usage \\ nil, waits \\ nil) do
    waits = waits || %{tool_ms: 0, approval_ms: 0, answer_ms: 0, calls: []}

    entry = %{
      turn: ctx.turn_id,
      turn_started_at: stamp(ctx.turn_started_at),
      step: timing.step,
      attempt: timing.attempt,
      outcome: outcome,
      started_at: DateTime.to_iso8601(timing.started_at),
      finished_at: DateTime.utc_now() |> DateTime.to_iso8601(),
      model_ms: model_ms,
      tool_ms: waits.tool_ms,
      approval_wait_ms: waits.approval_ms,
      answer_wait_ms: waits.answer_ms,
      retry_wait_ms: timing.retry_wait_ms,
      tools: waits.calls
    }

    send(ctx.session, {:loop_step_timing, Map.merge(entry, usage_counts(usage))})
  end

  defp stamp(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp stamp(other), do: other

  # TIME-5, CTX-6: input and output as the context indicator counts them, so the
  # same field means the same thing on any provider. A usage report that carries
  # neither records no counts (LOOP-22).
  defp usage_counts(usage) do
    counts =
      %{}
      |> put_count(:input_tokens, Context.provider_input_tokens(usage))
      |> put_count(:output_tokens, Context.provider_output_tokens(usage))

    if map_size(counts) == 0, do: %{}, else: counts
  end

  defp put_count(counts, _key, count) when not is_integer(count), do: counts
  defp put_count(counts, key, count), do: Map.put(counts, key, count)

  # RETRY-3: report the wait, then wait it and try the same step again. The
  # wait doesn't count against the wall-clock budget (RETRY-4, LOOP-20): the
  # loop wasn't working, and the schedule is what bounds the waiting. The next
  # attempt records the wait it followed (TIME-3).
  defp retry(ctx, request, history, step, tools, retries, delay, error) do
    send(ctx.session, {:loop_retry, retry_info(ctx, retries, delay, error)})
    if delay > 0, do: Process.sleep(delay)

    ask(
      %{ctx | approved_ms: ctx.approved_ms + delay},
      request,
      history,
      step,
      tools,
      retries + 1,
      delay
    )
  end

  # RETRY-3: what the session broadcasts and the page shows. `attempt` counts
  # the attempt about to be made, so the first retry is attempt 2.
  defp retry_info(ctx, retries, delay, error) do
    attempt = retries + 2
    of = length(ctx.retry_delays) + 1
    reason = error |> to_string() |> String.trim_trailing(".")

    %{
      attempt: attempt,
      of: of,
      delay_ms: delay,
      reason: reason,
      text: "#{reason}. Retrying #{wait_text(delay)} (attempt #{attempt} of #{of})."
    }
  end

  defp wait_text(0), do: "at once"

  defp wait_text(ms) when ms < 60_000 do
    seconds = div(ms + 999, 1000)
    "in #{seconds} #{if seconds == 1, do: "second", else: "seconds"}"
  end

  defp wait_text(ms), do: "in #{minutes(ms)}"

  # RETRY-5: the failure outlasted the schedule, so the turn ends with it —
  # saying what was done about it, unless nothing was.
  defp exhausted(error, 0), do: to_string(error)
  defp exhausted(error, retries), do: "#{error} (retried #{times(retries)})"

  defp times(1), do: "once"
  defp times(retries), do: "#{retries} times"

  # COMPACT-29: the mid-turn pass. The ladder may run deeper (COMPACT-14..16)
  # towards the target, eliding the cold prefix only — never the turn being run
  # and never a summary (COMPACT-5). Nothing happens under the trigger. When the
  # state advances, the session — the single source of truth — hears about it,
  # so it can save it and broadcast the new annotations and estimate
  # (COMPACT-24..COMPACT-27).
  defp trim(%{compaction: nil} = ctx, _history), do: ctx

  defp trim(ctx, history) do
    state =
      Compaction.trim(history, ctx.compaction,
        trigger: ctx.compaction_trigger,
        target: ctx.compaction_target,
        overhead: ctx.compaction_overhead
      )

    if state == ctx.compaction do
      ctx
    else
      send(ctx.session, {:loop_compaction, state})
      %{ctx | compaction: state}
    end
  end

  # COMPACT-2: the pure derivation of what the model is sent, from the full
  # history and the chat's compaction state. A loop without a compaction state
  # sends the history as it is.
  defp request_messages(%{compaction: nil}, history), do: history

  defp request_messages(ctx, history),
    do: Compaction.view(history, ctx.compaction).messages

  # VISION-3, VISION-9, VISION-14: the pictures the tool results in the request
  # recorded a look at (VISION-12) are read from the chat's workspace as the
  # request is built, and again at every step, so a result that stays in the view
  # keeps sending its picture — while the history itself keeps the paths and no
  # picture (VISION-15). A model that accepts none (VISION-4) is sent the
  # messages exactly as they are.
  defp with_images(ctx, messages),
    do: Images.attach(messages, ctx.workspace, ctx.llm_opts[:vision] == true)

  defp append(ctx, message), do: send(ctx.session, {:loop_append, message})

  # LOOP-24, LOOP-25: a call this turn has already made — same tool, same input
  # — is a repeated call. When its result is byte-identical to what that call
  # returned the time before, the loop appends its own notice to the result the
  # model is sent, and `ctx.repeats` carries the count LOOP-25's limit is
  # measured on. The call itself still runs, and the tool's own output is left
  # as the tool returned it.
  defp note_repeats(ctx, calls, results) do
    {results, repeats} =
      calls
      |> Enum.zip(results)
      |> Enum.map_reduce(ctx.repeats, &note_repeat/2)

    {results, %{ctx | repeats: repeats}}
  end

  defp note_repeat({call, result}, repeats) do
    key = {call.name, call.input}
    content = result.content

    case Map.get(repeats, key) do
      # The first time this turn makes this call there is nothing to compare
      # with, so its result is the tool's own.
      nil ->
        {result, Map.put(repeats, key, %{content: content, count: 1})}

      %{content: ^content, count: count} ->
        count = count + 1
        notice = repetition_notice(call.name, count)

        {%{result | content: content <> "\n\n" <> notice},
         Map.put(repeats, key, %{content: content, count: count})}

      # The answer changed, so this call isn't standing still any more.
      %{} ->
        {result, Map.put(repeats, key, %{content: content, count: 1})}
    end
  end

  # LOOP-24: the notice names the tool, says how many times in this turn the
  # identical call has now returned the identical result, and says that nothing
  # has changed since. It is the loop's notice, not the tool's output.
  defp repetition_notice(name, count) do
    "[Elia harness] The identical call to #{name} has now returned the identical " <>
      "result #{times(count)} in this turn, and nothing has changed since."
  end

  # LOOP-27, LOOP-28, STOP-6: an answer that carries neither text nor a tool
  # call says nothing — nothing for the user to read and nothing for the loop
  # to run — so it is not the model finishing the turn. The first one is given
  # the loop's own nudge, appended to the history, and the model is asked
  # again in the same turn; an answer that is empty again after that nudge
  # ends the turn with `:empty`, which the session writes into the transcript
  # as a stop.
  defp empty_or_done(ctx, message, history, step) do
    cond do
      String.trim(Message.text_content(message)) != "" -> :done
      ctx.nudged -> :empty
      true -> nudge(ctx, history, step)
    end
  end

  defp nudge(ctx, history, step) do
    nudge = Message.harness(@empty_nudge)
    append(ctx, nudge)
    step(%{ctx | nudged: true}, history ++ [nudge], step + 1)
  end

  # LOOP-10, LOOP-20, LOOP-21, TIME-3: returns the step's tool results and what
  # the step cost — how long the loop waited for the user (their approval
  # decisions and an answer to a question, which don't count against the
  # wall-clock budget) and how long running the tools took.
  defp run_tools(ctx, tools, calls, stop_reason) do
    checked = Enum.map(calls, &{&1, check(ctx, tools, &1, stop_reason)})

    # APPR-1, APPR-19: each call the user decides on goes with its approval, so
    # the session can tell `:required` — which the chat's auto-approved set may
    # wave through (APPR-8) — from `{:required, :always}`, which it may not.
    needs_approval =
      for {call, {:ok, _tool, approval}} <- checked, approval != :never, do: {call, approval}

    {decisions, approved_ms} = await_approval(ctx, needs_approval)

    # LOOP-21: a tool that asks the user is put to them before the step's tools
    # run, so the answer reaches it as `ctx[:answer]`. A call the user denied
    # (APPR-6) is not put to them.
    asking =
      for {call, {:ok, tool, _approval}} <- checked,
          tool.asks_user,
          Map.get(decisions, call.id, :approve) == :approve,
          do: call

    {answers, asked_ms} = await_input(ctx, asking)

    # TIME-3: the tools themselves, apart from the waiting above.
    started_ms = now_ms()

    # LOOP-26: unlinked, so a call whose process dies — killed through a link
    # of the tool's own, say — is that call's error result and not the loop's
    # crash. An unlinked worker outlives the loop, though, so each one is
    # guarded: a stopped turn still ends the calls it is running (SESS-43).
    loop = self()

    ran =
      Task.Supervisor.async_stream_nolink(
        Elia.Agent.TaskSupervisor,
        checked,
        fn {call, checked_call} ->
          guard(loop)
          run_checked(ctx, call, checked_call, decisions, answers)
        end,
        timeout: :infinity,
        ordered: true
      )
      |> Enum.zip(checked)
      |> Enum.map(fn
        {{:ok, ran}, _checked} -> ran
        {{:exit, reason}, {call, _checked_call}} -> died(ctx, call, reason, started_ms)
      end)

    waits = %{
      tool_ms: now_ms() - started_ms,
      approval_ms: approved_ms,
      answer_ms: asked_ms,
      calls: for(%{timing: %{} = timing} <- ran, do: timing)
    }

    {Enum.map(ran, & &1.result), waits}
  end

  # LOOP-10, TIME-4: one of the step's calls. A call that runs is timed; a call
  # the user denied, or one that never got past its check (LOOP-4, LOOP-5,
  # LOOP-7, LOOP-8, APPR-6), records no duration.
  defp run_checked(ctx, call, {:ok, tool, _approval}, decisions, answers) do
    if Map.get(decisions, call.id, :approve) == :approve do
      started_ms = now_ms()

      result = execute(ctx, call, tool, Map.get(answers, call.id))

      %{
        result: result,
        timing: %{name: call.name, ms: now_ms() - started_ms, failed: failed?(result)}
      }
    else
      %{
        result: Message.tool_result(call.id, "The user denied this tool call.", true),
        timing: nil
      }
    end
  end

  defp run_checked(_ctx, call, {:error, reason}, _decisions, _answers) do
    %{result: Message.tool_result(call.id, reason, true), timing: nil}
  end

  # SESS-43, LOOP-26: kills the calling worker if `loop` dies before it — what
  # a link did before the workers were unlinked, in that direction only. The
  # worker's commands go with it (SHELL-12). The guard ends with whichever goes
  # first.
  defp guard(loop) do
    worker = self()

    spawn(fn ->
      loop_ref = Process.monitor(loop)
      worker_ref = Process.monitor(worker)

      receive do
        {:DOWN, ^loop_ref, :process, _, _} -> Process.exit(worker, :kill)
        {:DOWN, ^worker_ref, :process, _, _} -> :ok
      end
    end)
  end

  # SESS-45: the session's death ends this loop. The loop is a task under
  # `Elia.Agent.TaskSupervisor`, not a child of the session, so nothing else
  # would end it: the session's `terminate/2` saves and returns (SESS-44), and a
  # kill runs nothing at all. The worker guards above then end the calls the turn
  # was running, and their commands with them (SESS-43, SHELL-12), so a turn does
  # not go on calling the model or writing to the workspace for a chat that has
  # no session. Ends with whichever goes first — the same shape as `guard/1`.
  defp own(session) do
    loop = self()

    spawn(fn ->
      session_ref = Process.monitor(session)
      loop_ref = Process.monitor(loop)

      receive do
        {:DOWN, ^session_ref, :process, _, _} -> Process.exit(loop, :kill)
        {:DOWN, ^loop_ref, :process, _, _} -> :ok
      end
    end)
  end

  # LOOP-26: the process running a call died, so it never sent its `:done`
  # (LOOP-11) or its result. Only a call that ran can die there, so it is timed
  # (TIME-4) — from the start of the step's tools, as its own start died with it.
  defp died(ctx, call, reason, started_ms) do
    send(ctx.session, {:loop_tool_status, call.id, :done})

    %{
      result:
        Message.tool_result(
          call.id,
          "Tool crashed: " <> Exception.format_banner(:exit, reason),
          true
        ),
      timing: %{name: call.name, ms: now_ms() - started_ms, failed: true}
    }
  end

  # TIME-4: a call failed when its result is an error — what LOOP-12 answers a
  # crash with, and what a tool that returns `{:error, output}` gives.
  defp failed?(%{is_error: true}), do: true
  defp failed?(_result), do: false

  defp check(_ctx, _tools, _call, :max_tokens) do
    {:error, "Not run: your output hit the token limit, so this tool call may be incomplete."}
  end

  defp check(_ctx, _tools, %{invalid_input: raw}, _) when is_binary(raw) do
    {:error, Jason.encode!(%{"INVALID_JSON" => raw})}
  end

  defp check(ctx, tools, call, _) do
    with {:ok, tool} <- Map.fetch(tools, call.name) |> or_error("Unknown tool: #{call.name}"),
         :ok <- Tool.validate(tool, call.input) do
      case Tool.approval(tool, call.input, ctx.tool_ctx) do
        {:deny, reason} -> {:error, reason}
        approval -> {:ok, tool, approval}
      end
    end
  end

  defp or_error(:error, message), do: {:error, message}
  defp or_error(ok, _message), do: ok

  defp await_approval(_ctx, []), do: {%{}, 0}

  defp await_approval(ctx, calls) do
    # ISOL-15, ISOL-17: the step's jail goes with the calls, so the prompt the
    # user decides on says the jail they will run under.
    send(ctx.session, {:loop_await_approval, self(), calls, ctx.tool_ctx[:jail]})
    started = now_ms()

    receive do
      {:approval_decisions, decisions} -> {decisions, now_ms() - started}
    end
  end

  # LOOP-21, ASK-6: the step's questions, all put to the user at once (APPR-3);
  # the session releases the loop once every one of them has an answer.
  defp await_input(_ctx, []), do: {%{}, 0}

  defp await_input(ctx, calls) do
    send(ctx.session, {:loop_await_input, self(), calls})
    started = now_ms()

    receive do
      {:input_answers, answers} -> {answers, now_ms() - started}
    end
  end

  defp execute(ctx, call, tool, answer) do
    send(ctx.session, {:loop_tool_status, call.id, :running})

    context = ctx.tool_ctx |> Map.put(:call_id, call.id) |> Map.put(:answer, answer)

    # SNAP-5: the tree the call runs in, snapshotted as it is before the call —
    # the newest snapshot of it, or the first one where it has none — so the
    # pair of a chat's first call in a tree starts at the tree the chat found.
    dir = snapshot_dir(call, context)
    before = dir && Elia.Snapshot.current(dir)

    # VISION-12: a tool may return facts about its call — the picture a look
    # recorded — which ride on the call's own tool result and are never sent to
    # a model (LLM-6, LLM-32).
    {output, is_error, facts} = call_tool(tool, call, context)

    # SNAP-6: the pair the call is bracketed by rides on that call's own tool
    # result beside the call's own facts (VISION-12), which the chat saves and
    # reads back (SNAP-7); the result's text stays the command's output and exit
    # status, which is what the model is sent (SNAP-8). SNAP-9: where no pair can
    # be taken — a directory that is no git work tree, or a git that fails or
    # times out — the call's result is the same one it would have had without a
    # snapshot at all.
    facts =
      case dir && Elia.Snapshot.record(dir, before) do
        nil -> facts
        pair -> Map.put(facts, :snapshot, pair)
      end

    send(ctx.session, {:loop_tool_status, call.id, :done})
    Message.tool_result(call.id, output, is_error, facts)
  end

  # LOOP-26: the call's own failure — a crash, an exit (a `GenServer.call` that
  # times out, or whose server is gone) or a throw — is kept as its result's
  # text, so the step carries on.
  defp call_tool(tool, call, context) do
    try do
      case Tool.call(tool, call.input, context) do
        {:ok, output} -> {output, false, %{}}
        {:ok, output, facts} -> {output, false, facts}
        {:error, output} -> {output, true, %{}}
        {:error, output, facts} -> {output, true, facts}
      end
    rescue
      e -> {"Tool crashed: " <> Exception.message(e), true, %{}}
    catch
      kind, reason -> {"Tool crashed: " <> Exception.format_banner(kind, reason), true, %{}}
    end
  end

  # SNAP-6: a `shell` call is the one that changes a tree through the shell, and
  # the tree it runs in is the directory its own context resolves against
  # (WD-1) — the chat's working directory for the step, not the tree its jail
  # holds (ISOL-13).
  defp snapshot_dir(%{name: "shell"}, context), do: Elia.Workdir.of(context)
  defp snapshot_dir(_call, _context), do: nil
end
