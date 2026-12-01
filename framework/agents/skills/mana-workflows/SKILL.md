---
name: mana-workflows
description: Build durable multi-day workflows over PostgreSQL and Oban with `Mana.Workflow`. Use instead of chaining ad-hoc Oban workers, cron table scans, or stage columns for lifecycle/trial/reminder/onboarding flows.
---

# Mana.Workflow — durable workflows for agents

Use `Mana.Workflow` whenever a business flow spans multiple steps, days, sleeps, or external events (onboarding drips, trial/courtesy reminders, payout/approval waits, multi-step fulfillment).

## Setup
1. Migration:
   ```elixir
   defmodule MyApp.Repo.Migrations.AddManaWorkflows do
     use Ecto.Migration
     def up, do: Mana.Workflow.Migration.up()
     def down, do: Mana.Workflow.Migration.down()
   end
   ```
2. Config:
   ```elixir
   config :mana_core, workflow_repo: MyApp.Repo
   ```
   Ensure Oban configures a `:workflows` queue.

## Writing a deterministic workflow
```elixir
defmodule MyApp.Workflows.CourtesyReminder do
  use Mana.Workflow, queue: :workflows, max_attempts: 5

  @impl true
  def run(ctx, %{"user_id" => user_id}) do
    user = step(ctx, :load_user, fn -> MyApp.Accounts.get_user!(user_id) end)
    step(ctx, :send_welcome, fn -> MyApp.Email.deliver_welcome(user) end)

    sleep(ctx, days: 12)

    case wait_event(ctx, "subscribed", timeout: [days: 3]) do
      {:ok, payload} ->
        step(ctx, :log_converted, fn -> {:converted, payload} end)

      :timeout ->
        step(ctx, :send_last_day, fn -> MyApp.Email.deliver_last_day(user) end)
    end
  end
end
```

## Rules for deterministic replay
- **Wrap every side effect and non-deterministic read** (DB reads that can change, HTTP calls, emails, random IDs, `DateTime.utc_now()`) inside `step(ctx, :unique_key, fn -> ... end)`.
- **Never change step keys** of in-flight runs incompatibly; keep `step_key` stable and descriptive.
- **Always pass an `idempotency_key`** to `start/2` (e.g. `"courtesy:#{user.id}:2026-12"`) so duplicate triggers never start two runs.
- **Deliver external events** with `Mana.Workflow.signal({MyWorkflow, key}, "subscribed", payload, repo: MyApp.Repo)`.
- **Cancel obsolete runs** cleanly with `Mana.Workflow.cancel/2`.
- **Test multi-day flows in milliseconds** by passing `clock: fn -> fake_now end` to `start/2` and `Mana.Workflow.execute/2`.
