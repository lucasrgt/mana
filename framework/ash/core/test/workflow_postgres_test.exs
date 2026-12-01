defmodule Mana.WorkflowPostgresTest do
  use ExUnit.Case, async: false
  @moduletag :postgres

  alias Mana.Workflow

  defmodule TrialWorkflow do
    use Mana.Workflow, queue: :workflows, max_attempts: 5

    @impl true
    def run(ctx, %{"user_id" => user_id, "fail_second_once" => fail_once}) do
      counter = :persistent_term.get({__MODULE__, :counter})

      welcome =
        step(ctx, :welcome, fn ->
          :atomics.add(counter, 1, 1)
          {:welcomed, user_id}
        end)

      sleep(ctx, days: 3)

      _second =
        step(ctx, :mid_check, fn ->
          count = :atomics.add_get(counter, 2, 1)
          if fail_once and count == 1, do: raise("transient resend 503")
          :checked
        end)

      outcome =
        case wait_event(ctx, "subscribed", timeout: [days: 4]) do
          {:ok, payload} -> {:converted, payload["plan"]}
          :timeout -> step(ctx, :final_nudge, fn -> :nudged end)
        end

      %{welcome: welcome, outcome: outcome}
    end
  end

  setup_all do
    PostgresTest.Harness.start!()
  end

  setup do
    PostgresTest.Harness.reset!()
    counter = :atomics.new(3, signed: false)
    :persistent_term.put({TrialWorkflow, :counter}, counter)
    on_exit(fn -> :persistent_term.erase({TrialWorkflow, :counter}) end)
    %{counter: counter}
  end

  test "replays steps without re-executing, sleeps across days, survives failure, and resumes on event",
       %{
         counter: counter
       } do
    t0 = ~U[2026-12-01 10:00:00.000000Z]

    {:ok, run} =
      TrialWorkflow.start(
        %{user_id: "u-1", fail_second_once: true},
        idempotency_key: "trial:u-1",
        repo: PostgresTest.Repo,
        clock: fn -> t0 end
      )

    # Idempotent start returns the same run without duplicating jobs.
    {:ok, same} =
      TrialWorkflow.start(
        %{user_id: "u-1", fail_second_once: true},
        idempotency_key: "trial:u-1",
        repo: PostgresTest.Repo,
        clock: fn -> t0 end
      )

    assert same.id == run.id

    # Turn 1: executes :welcome, persists it, hits sleep(days: 3) and suspends cleanly.
    assert {:ok, :sleeping} ==
             Workflow.execute(run.id, repo: PostgresTest.Repo, clock: fn -> t0 end)

    assert :atomics.get(counter, 1) == 1

    # Early wakeup before 3 days stays sleeping and NEVER re-runs :welcome.
    t1 = DateTime.add(t0, 2, :day)

    assert {:ok, :sleeping} ==
             Workflow.execute(run.id, repo: PostgresTest.Repo, clock: fn -> t1 end)

    assert :atomics.get(counter, 1) == 1

    # Turn 2 after 3 days: sleep finishes, :mid_check fails once; :welcome still NOT re-run!
    t3 = DateTime.add(t0, 3, :day)

    assert_raise RuntimeError, "transient resend 503", fn ->
      Workflow.execute(run.id, repo: PostgresTest.Repo, clock: fn -> t3 end)
    end

    assert :atomics.get(counter, 1) == 1
    assert :atomics.get(counter, 2) == 1

    # Retry succeeds on :mid_check and suspends waiting for "subscribed" event.
    assert {:ok, :waiting_event} ==
             Workflow.execute(run.id, repo: PostgresTest.Repo, clock: fn -> t3 end)

    assert :atomics.get(counter, 1) == 1
    assert :atomics.get(counter, 2) == 2

    # Signal delivers "subscribed" event; next turn completes with the payload!
    t4 = DateTime.add(t3, 1, :day)

    assert {:ok, _} =
             Workflow.signal({TrialWorkflow, "trial:u-1"}, "subscribed", %{"plan" => "pro"},
               repo: PostgresTest.Repo,
               clock: fn -> t4 end
             )

    assert {:ok, :completed} ==
             Workflow.execute(run.id, repo: PostgresTest.Repo, clock: fn -> t4 end)

    state = Workflow.get(run.id, repo: PostgresTest.Repo)
    assert state.run.status == "completed"
    assert state.output == %{welcome: {:welcomed, "u-1"}, outcome: {:converted, "pro"}}
    assert :atomics.get(counter, 1) == 1
    assert :atomics.get(counter, 2) == 2
  end

  test "wait_event times out when deadline passes and runs timeout branch", %{counter: counter} do
    t0 = ~U[2026-12-01 10:00:00.000000Z]

    {:ok, run} =
      TrialWorkflow.start(
        %{user_id: "u-2", fail_second_once: false},
        idempotency_key: "trial:u-2",
        repo: PostgresTest.Repo,
        clock: fn -> t0 end
      )

    assert {:ok, :sleeping} ==
             Workflow.execute(run.id, repo: PostgresTest.Repo, clock: fn -> t0 end)

    t3 = DateTime.add(t0, 3, :day)

    assert {:ok, :waiting_event} ==
             Workflow.execute(run.id, repo: PostgresTest.Repo, clock: fn -> t3 end)

    # Advance 4 more days past the wait_event timeout.
    t7 = DateTime.add(t3, 4, :day)

    assert {:ok, :completed} ==
             Workflow.execute(run.id, repo: PostgresTest.Repo, clock: fn -> t7 end)

    state = Workflow.get(run.id, repo: PostgresTest.Repo)
    assert state.run.status == "completed"
    assert state.output == %{welcome: {:welcomed, "u-2"}, outcome: :nudged}
    assert :atomics.get(counter, 1) == 1
  end

  test "cancel stops future wakeups cleanly" do
    t0 = ~U[2026-12-01 10:00:00.000000Z]

    {:ok, run} =
      TrialWorkflow.start(
        %{user_id: "u-3", fail_second_once: false},
        idempotency_key: "trial:u-3",
        repo: PostgresTest.Repo,
        clock: fn -> t0 end
      )

    assert {:ok, :sleeping} ==
             Workflow.execute(run.id, repo: PostgresTest.Repo, clock: fn -> t0 end)

    assert {:ok, cancelled} =
             Workflow.cancel(run.id, repo: PostgresTest.Repo, clock: fn -> t0 end)

    assert cancelled.status == "cancelled"

    t5 = DateTime.add(t0, 5, :day)

    assert {:ok, :cancelled} ==
             Workflow.execute(run.id, repo: PostgresTest.Repo, clock: fn -> t5 end)
  end
end
