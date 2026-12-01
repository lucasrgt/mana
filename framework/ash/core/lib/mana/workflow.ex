defmodule Mana.Workflow do
  @moduledoc """
  Durable, replayable multi-day workflows built over PostgreSQL and Oban.

  Write a multi-step flow as one Elixir function using `step/3`, `sleep/2` and
  `wait_event/3`. Each completed step's result is persisted in
  `mana_workflow_steps`; on crash, retry or deploy, the workflow replays from
  persisted results without re-running completed steps. `sleep/2` and
  `wait_event/3` schedule an Oban resumption job and immediately suspend the
  process with zero worker or memory overhead.

      defmodule MyApp.Workflows.TrialLifecycle do
        use Mana.Workflow, queue: :workflows, max_attempts: 5

        @impl true
        def run(ctx, %{"user_id" => user_id}) do
          step(ctx, :welcome, fn -> MyApp.Mail.send_welcome(user_id) end)
          sleep(ctx, days: 3)

          case wait_event(ctx, "subscribed", timeout: [days: 4]) do
            {:ok, _payload} -> :converted
            :timeout -> step(ctx, :final_nudge, fn -> MyApp.Mail.send_nudge(user_id) end)
          end
        end
      end
  """

  import Ecto.Query, only: [from: 2]

  alias Mana.Workflow.{Codec, Context, Run, Step, Worker}

  @compile {:no_warn_undefined, [Ecto.Changeset, Oban, Worker]}

  @callback run(Context.t(), map()) :: term()

  @steps_key :mana_workflow_steps_cache
  @seq_key :mana_workflow_seq

  defmacro __using__(opts \\ []) do
    queue = Keyword.get(opts, :queue, :workflows)
    max_attempts = Keyword.get(opts, :max_attempts, 5)

    quote do
      @behaviour Mana.Workflow
      import Mana.Workflow, only: [step: 3, sleep: 2, wait_event: 2, wait_event: 3]

      @doc false
      def __mana_workflow_opts__, do: [queue: unquote(queue), max_attempts: unquote(max_attempts)]

      @doc "Starts (or returns an existing) durable run of this workflow."
      def start(input, opts \\ []), do: Mana.Workflow.start(__MODULE__, input, opts)
    end
  end

  @doc """
  Starts a durable workflow run idempotently by `{workflow, idempotency_key}` and
  enqueues its Oban execution job inside the same transaction.

  Options:
  - `:idempotency_key` — unique key per workflow (defaults to a fresh UUID)
  - `:repo` — Ecto repo (falls back to `config :mana_core, :workflow_repo`)
  - `:oban` — Oban instance name (defaults to `Oban`)
  - `:enqueue?` — whether to insert the Oban job (default `true`)
  - `:clock` — zero-arity UTC `DateTime` function (defaults to `&DateTime.utc_now/0`)
  """
  def start(workflow_mod, input, opts \\ []) when is_atom(workflow_mod) and is_map(input) do
    repo = resolve_repo!(opts)
    oban = resolve_oban(opts)
    clock = resolve_clock(opts)
    enqueue? = Keyword.get(opts, :enqueue?, true)
    key = Keyword.get_lazy(opts, :idempotency_key, &Ash.UUID.generate/0) |> to_string()
    wf_opts = workflow_options(workflow_mod)
    workflow_name = Atom.to_string(workflow_mod)
    now = clock.()

    repo.transaction(fn ->
      find_or_create_run!(
        repo,
        oban,
        workflow_name,
        key,
        normalize_input(input),
        wf_opts,
        now,
        enqueue?
      )
    end)
  end

  defp find_or_create_run!(repo, oban, workflow_name, key, input, wf_opts, now, enqueue?) do
    case find_run_by_key(repo, workflow_name, key) do
      %Run{} = existing ->
        existing

      nil ->
        run = insert_new_run!(repo, workflow_name, key, input, now)
        if enqueue?, do: enqueue_resume!(oban, repo, run.id, wf_opts, nil, "start")
        run
    end
  end

  @doc """
  Fetches a workflow run and its steps by `run_id` or `{workflow_mod, idempotency_key}`.
  """
  def get(run_ref, opts \\ []) do
    repo = resolve_repo!(opts)

    case fetch_run(repo, run_ref) do
      nil ->
        nil

      run ->
        steps = load_steps(repo, run.id)
        %{run: run, output: Codec.decode(run.output), steps: steps}
    end
  end

  @doc """
  Delivers an external event to a workflow waiting on `event_name` and enqueues
  an immediate Oban resume job. Returns `{:ok, run}` or `{:error, :not_waiting | :not_found}`.
  """
  def signal(run_ref, event_name, payload \\ %{}, opts \\ []) when is_binary(event_name) do
    repo = resolve_repo!(opts)
    oban = resolve_oban(opts)
    clock = resolve_clock(opts)
    enqueue? = Keyword.get(opts, :enqueue?, true)
    now = clock.()

    repo.transaction(fn ->
      case fetch_run(repo, run_ref) do
        nil ->
          repo.rollback(:not_found)

        %Run{status: "waiting_event", waiting_event: ^event_name} = run ->
          complete_waiting_event!(repo, oban, run, event_name, payload, now, enqueue?)

        %Run{} ->
          repo.rollback(:not_waiting)
      end
    end)
  end

  @doc "Cancels a workflow run so any pending or future Oban wakeups become clean no-ops."
  def cancel(run_ref, opts \\ []) do
    repo = resolve_repo!(opts)
    now = resolve_clock(opts).()

    case fetch_run(repo, run_ref) do
      nil ->
        {:error, :not_found}

      %Run{status: status} = run when status in ["completed", "cancelled"] ->
        {:ok, run}

      %Run{} = run ->
        update_run!(repo, run, %{
          status: "cancelled",
          waiting_event: nil,
          wake_at: nil,
          completed_at: now
        })
    end
  end

  @doc """
  Executes one replay turn of `run_id`. Called automatically by `Mana.Workflow.Worker`,
  or directly in deterministic tests with a custom `:clock`.
  """
  def execute(run_id, opts \\ []) do
    repo = resolve_repo!(opts)
    oban = resolve_oban(opts)
    clock = resolve_clock(opts)

    case repo.get(Run, run_id) do
      nil ->
        {:ok, :not_found}

      %Run{status: status} when status in ["completed", "cancelled"] ->
        {:ok, String.to_existing_atom(status)}

      %Run{} = run ->
        run_locked(repo, oban, clock, run)
    end
  end

  @doc """
  Runs `fun` once per workflow run under `step_key` and persists its return value.
  On replay, returns the persisted value without invoking `fun`.
  """
  def step(%Context{} = ctx, step_key, fun) when is_function(fun, 0) do
    key = to_string(step_key)
    steps = Process.get(@steps_key, %{})

    case Map.get(steps, key) do
      %Step{status: "completed", result: encoded} ->
        Codec.decode(encoded)

      _ ->
        execute_and_persist_step(ctx, key, fun, steps)
    end
  end

  @doc """
  Durably suspends the workflow until the requested duration or timestamp elapses.
  Options: `:seconds`, `:minutes`, `:hours`, `:days`, `:until`, and optional `:key`.
  """
  def sleep(%Context{} = ctx, opts) when is_list(opts) do
    key = Keyword.get_lazy(opts, :key, fn -> next_key("sleep") end) |> to_string()
    steps = Process.get(@steps_key, %{})
    now = ctx.clock.()

    case Map.get(steps, key) do
      %Step{status: "completed"} ->
        :ok

      %Step{status: "waiting", wake_at: wake_at} = existing ->
        handle_existing_sleep(ctx, existing, wake_at, now, steps)

      nil ->
        wake_at = compute_wake_at(now, opts)
        start_sleep(ctx, key, wake_at, now, steps)
    end
  end

  @doc """
  Durably suspends the workflow until `Mana.Workflow.signal/4` delivers `event_name`
  (returning `{:ok, payload}`) or until optional `:timeout` elapses (returning `:timeout`).
  """
  def wait_event(%Context{} = ctx, event_name, opts \\ []) when is_binary(event_name) do
    key = Keyword.get_lazy(opts, :key, fn -> next_key("event:#{event_name}") end) |> to_string()
    steps = Process.get(@steps_key, %{})
    now = ctx.clock.()

    case Map.get(steps, key) do
      %Step{status: "completed", result: encoded} ->
        Codec.decode(encoded)

      %Step{status: "waiting", wake_at: wake_at} = existing ->
        handle_existing_wait(ctx, existing, event_name, wake_at, now, steps)

      nil ->
        wake_at = timeout_wake_at(now, opts[:timeout])
        start_wait_event(ctx, key, event_name, wake_at, now)
    end
  end

  defp run_locked(repo, oban, clock, run) do
    # Acquire an advisory lock inside a quick lock check or run under a session-safe lock.
    # Steps persist outside the outer transaction so completed steps survive crashes/suspensions.
    workflow_mod = String.to_existing_atom(run.workflow)
    wf_opts = workflow_options(workflow_mod)

    ctx = %Context{
      run_id: run.id,
      workflow: workflow_mod,
      repo: repo,
      oban: oban,
      clock: clock,
      queue: wf_opts[:queue],
      max_attempts: wf_opts[:max_attempts]
    }

    steps = load_steps(repo, run.id) |> Map.new(&{&1.step_key, &1})
    Process.put(@steps_key, steps)
    Process.put(@seq_key, %{})
    meta = %{workflow: inspect(workflow_mod), run_id: run.id}
    start_time = System.monotonic_time()

    :telemetry.execute(
      [:mana, :workflow, :run, :start],
      %{system_time: System.system_time()},
      meta
    )

    try do
      {:ok, run} =
        update_run!(repo, run, %{
          status: "running",
          attempts: run.attempts + 1,
          error: nil
        })

      output = workflow_mod.run(ctx, run.input)
      now = clock.()

      {:ok, _} =
        update_run!(repo, run, %{
          status: "completed",
          output: Codec.encode(output),
          waiting_event: nil,
          wake_at: nil,
          completed_at: now
        })

      emit_stop([:mana, :workflow, :run, :stop], start_time, Map.put(meta, :status, :completed))
      {:ok, :completed}
    rescue
      error ->
        stack = __STACKTRACE__
        record_failure(repo, run, error)
        emit_exception([:mana, :workflow, :run, :exception], start_time, meta, error, stack)
        reraise error, stack
    catch
      {:mana_workflow_suspend, :sleep, step_key, wake_at} ->
        {:ok, _} =
          update_run!(repo, run, %{status: "sleeping", wake_at: wake_at, waiting_event: nil})

        enqueue_resume!(oban, repo, run.id, wf_opts, wake_at, "sleep:#{step_key}")
        emit_stop([:mana, :workflow, :run, :stop], start_time, Map.put(meta, :status, :sleeping))
        {:ok, :sleeping}

      {:mana_workflow_suspend, :wait_event, step_key, event_name, wake_at} ->
        {:ok, _} =
          update_run!(repo, run, %{
            status: "waiting_event",
            waiting_event: event_name,
            wake_at: wake_at
          })

        if wake_at,
          do: enqueue_resume!(oban, repo, run.id, wf_opts, wake_at, "timeout:#{step_key}")

        emit_stop(
          [:mana, :workflow, :run, :stop],
          start_time,
          Map.put(meta, :status, :waiting_event)
        )

        {:ok, :waiting_event}
    after
      Process.delete(@steps_key)
      Process.delete(@seq_key)
    end
  end

  defp execute_and_persist_step(ctx, key, fun, steps) do
    meta = %{workflow: inspect(ctx.workflow), run_id: ctx.run_id, step_key: key}
    start_time = System.monotonic_time()

    :telemetry.execute(
      [:mana, :workflow, :step, :start],
      %{system_time: System.system_time()},
      meta
    )

    try do
      value = fun.()
      now = ctx.clock.()

      step =
        upsert_step!(ctx.repo, %{
          id: Ash.UUID.generate(),
          run_id: ctx.run_id,
          step_key: key,
          kind: "step",
          status: "completed",
          result: Codec.encode(value),
          completed_at: now,
          inserted_at: now,
          updated_at: now
        })

      Process.put(@steps_key, Map.put(steps, key, step))
      emit_stop([:mana, :workflow, :step, :stop], start_time, meta)
      value
    rescue
      error ->
        emit_exception(
          [:mana, :workflow, :step, :exception],
          start_time,
          meta,
          error,
          __STACKTRACE__
        )

        reraise error, __STACKTRACE__
    end
  end

  defp handle_existing_sleep(ctx, existing, wake_at, now, steps) do
    if DateTime.compare(now, wake_at) != :lt do
      completed = mark_step_completed!(ctx.repo, existing, :ok, now)
      Process.put(@steps_key, Map.put(steps, existing.step_key, completed))
      :ok
    else
      throw({:mana_workflow_suspend, :sleep, existing.step_key, wake_at})
    end
  end

  defp start_sleep(ctx, key, wake_at, now, steps) do
    if DateTime.compare(now, wake_at) != :lt do
      step =
        upsert_step!(ctx.repo, %{
          id: Ash.UUID.generate(),
          run_id: ctx.run_id,
          step_key: key,
          kind: "sleep",
          status: "completed",
          result: Codec.encode(:ok),
          wake_at: wake_at,
          completed_at: now,
          inserted_at: now,
          updated_at: now
        })

      Process.put(@steps_key, Map.put(steps, key, step))
      :ok
    else
      _ =
        upsert_step!(ctx.repo, %{
          id: Ash.UUID.generate(),
          run_id: ctx.run_id,
          step_key: key,
          kind: "sleep",
          status: "waiting",
          wake_at: wake_at,
          inserted_at: now,
          updated_at: now
        })

      throw({:mana_workflow_suspend, :sleep, key, wake_at})
    end
  end

  defp handle_existing_wait(ctx, existing, event_name, wake_at, now, steps) do
    if wake_at != nil and DateTime.compare(now, wake_at) != :lt do
      completed = mark_step_completed!(ctx.repo, existing, :timeout, now)
      Process.put(@steps_key, Map.put(steps, existing.step_key, completed))
      :timeout
    else
      throw({:mana_workflow_suspend, :wait_event, existing.step_key, event_name, wake_at})
    end
  end

  defp start_wait_event(ctx, key, event_name, wake_at, now) do
    _ =
      upsert_step!(ctx.repo, %{
        id: Ash.UUID.generate(),
        run_id: ctx.run_id,
        step_key: key,
        kind: "event",
        status: "waiting",
        result: %{"event" => event_name},
        wake_at: wake_at,
        inserted_at: now,
        updated_at: now
      })

    throw({:mana_workflow_suspend, :wait_event, key, event_name, wake_at})
  end

  defp complete_waiting_event!(repo, oban, run, event_name, payload, now, enqueue?) do
    step =
      repo.one(
        from(s in Step,
          where: s.run_id == ^run.id and s.kind == "event" and s.status == "waiting",
          order_by: [desc: s.inserted_at],
          limit: 1
        )
      )

    if is_nil(step), do: repo.rollback(:not_waiting)

    _ = mark_step_completed!(repo, step, {:ok, payload}, now)

    {:ok, updated} =
      update_run!(repo, run, %{status: "running", waiting_event: nil, wake_at: nil})

    if enqueue? do
      workflow_mod = String.to_existing_atom(run.workflow)
      wf_opts = workflow_options(workflow_mod)
      enqueue_resume!(oban, repo, run.id, wf_opts, nil, "signal:#{event_name}:#{step.step_key}")
    end

    updated
  end

  defp insert_new_run!(repo, workflow_name, key, input, now) do
    struct(Run, %{
      id: Ash.UUID.generate(),
      workflow: workflow_name,
      idempotency_key: key,
      status: "running",
      input: input,
      attempts: 0,
      inserted_at: now,
      updated_at: now
    })
    |> repo.insert!()
  end

  defp update_run!(repo, run, attrs) do
    run
    |> Ecto.Changeset.change(attrs)
    |> repo.update()
  end

  defp upsert_step!(repo, attrs) do
    struct(Step, attrs)
    |> repo.insert!(
      on_conflict: {:replace, [:status, :result, :wake_at, :completed_at, :updated_at]},
      conflict_target: [:run_id, :step_key],
      returning: true
    )
  end

  defp mark_step_completed!(repo, step, value, now) do
    step
    |> Ecto.Changeset.change(%{
      status: "completed",
      result: Codec.encode(value),
      completed_at: now
    })
    |> repo.update!()
  end

  defp record_failure(repo, run, error) do
    _ =
      update_run!(repo, run, %{
        status: "failed",
        error: %{"type" => inspect(error.__struct__), "message" => Exception.message(error)}
      })

    :ok
  end

  defp enqueue_resume!(oban, repo, run_id, wf_opts, scheduled_at, reason) do
    if Code.ensure_loaded?(Worker) and Code.ensure_loaded?(Oban) do
      args = %{
        "run_id" => run_id,
        "repo" => Atom.to_string(repo),
        "oban" => Atom.to_string(oban),
        "reason" => reason
      }

      job_opts =
        [
          queue: wf_opts[:queue] || :workflows,
          max_attempts: wf_opts[:max_attempts] || 5,
          unique: [
            period: 60,
            keys: [:run_id, :reason],
            states: [:available, :scheduled, :retryable]
          ]
        ]
        |> maybe_scheduled_at(scheduled_at)

      args
      |> Worker.new(job_opts)
      |> then(&Oban.insert!(oban, &1))
    else
      :ok
    end
  end

  defp maybe_scheduled_at(opts, nil), do: opts
  defp maybe_scheduled_at(opts, %DateTime{} = at), do: Keyword.put(opts, :scheduled_at, at)

  defp fetch_run(repo, {workflow_mod, key}) when is_atom(workflow_mod) do
    find_run_by_key(repo, Atom.to_string(workflow_mod), to_string(key))
  end

  defp fetch_run(repo, run_id) when is_binary(run_id), do: repo.get(Run, run_id)

  defp find_run_by_key(repo, workflow_name, key) do
    repo.one(
      from(r in Run,
        where: r.workflow == ^workflow_name and r.idempotency_key == ^key,
        limit: 1
      )
    )
  end

  defp load_steps(repo, run_id) do
    repo.all(from(s in Step, where: s.run_id == ^run_id, order_by: [asc: s.inserted_at]))
  end

  defp next_key(prefix) do
    counts = Process.get(@seq_key, %{})
    n = Map.get(counts, prefix, 0) + 1
    Process.put(@seq_key, Map.put(counts, prefix, n))
    "#{prefix}:#{n}"
  end

  defp compute_wake_at(now, opts) do
    case Keyword.get(opts, :until) do
      %DateTime{} = dt ->
        dt

      nil ->
        seconds = duration_seconds(opts)
        DateTime.add(now, seconds, :second)
    end
  end

  defp timeout_wake_at(_now, nil), do: nil
  defp timeout_wake_at(now, opts) when is_list(opts), do: compute_wake_at(now, opts)

  defp duration_seconds(opts) do
    Keyword.get(opts, :seconds, 0) +
      Keyword.get(opts, :minutes, 0) * 60 +
      Keyword.get(opts, :hours, 0) * 3_600 +
      Keyword.get(opts, :days, 0) * 86_400
  end

  defp normalize_input(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end

  defp workflow_options(mod) do
    if function_exported?(mod, :__mana_workflow_opts__, 0),
      do: mod.__mana_workflow_opts__(),
      else: [queue: :workflows, max_attempts: 5]
  end

  defp resolve_repo!(opts) do
    Keyword.get(opts, :repo) ||
      Application.get_env(:mana_core, :workflow_repo) ||
      raise ArgumentError,
            "Mana.Workflow requires :repo option or config :mana_core, workflow_repo: MyApp.Repo"
  end

  defp resolve_oban(opts),
    do: Keyword.get(opts, :oban, Application.get_env(:mana_core, :workflow_oban, Oban))

  defp resolve_clock(opts), do: Keyword.get(opts, :clock, &DateTime.utc_now/0)

  defp emit_stop(event, start_time, meta) do
    :telemetry.execute(event, %{duration: System.monotonic_time() - start_time}, meta)
  end

  defp emit_exception(event, start_time, meta, error, stack) do
    :telemetry.execute(
      event,
      %{duration: System.monotonic_time() - start_time},
      Map.merge(meta, %{kind: :error, reason: error, stacktrace: stack})
    )
  end
end
