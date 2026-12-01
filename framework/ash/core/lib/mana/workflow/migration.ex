if Code.ensure_loaded?(Ecto.Migration) do
  defmodule Mana.Workflow.Migration do
    @moduledoc """
    Creates the `mana_workflow_runs` and `mana_workflow_steps` tables used by
    `Mana.Workflow`. Call from an application migration:

        defmodule MyApp.Repo.Migrations.AddManaWorkflows do
          use Ecto.Migration
          def up, do: Mana.Workflow.Migration.up()
          def down, do: Mana.Workflow.Migration.down()
        end
    """
    use Ecto.Migration

    def up(opts \\ []) do
      prefix = Keyword.get(opts, :prefix)
      table_opts = if(prefix, do: [prefix: prefix], else: [])

      create_if_not_exists table(:mana_workflow_runs, [primary_key: false] ++ table_opts) do
        add(:id, :uuid, primary_key: true)
        add(:workflow, :text, null: false)
        add(:idempotency_key, :text, null: false)
        add(:status, :text, null: false, default: "running")
        add(:input, :map, null: false, default: %{})
        add(:output, :map)
        add(:error, :map)
        add(:waiting_event, :text)
        add(:wake_at, :utc_datetime_usec)
        add(:attempts, :integer, null: false, default: 0)
        add(:completed_at, :utc_datetime_usec)
        timestamps(type: :utc_datetime_usec)
      end

      create_if_not_exists(
        unique_index(
          :mana_workflow_runs,
          [:workflow, :idempotency_key],
          [name: :mana_workflow_runs_workflow_key_index] ++ table_opts
        )
      )

      create_if_not_exists(
        index(
          :mana_workflow_runs,
          [:status, :wake_at],
          [name: :mana_workflow_runs_status_wake_index] ++ table_opts
        )
      )

      create_if_not_exists table(:mana_workflow_steps, [primary_key: false] ++ table_opts) do
        add(:id, :uuid, primary_key: true)

        add(
          :run_id,
          references(:mana_workflow_runs, [type: :uuid, on_delete: :delete_all] ++ table_opts),
          null: false
        )

        add(:step_key, :text, null: false)
        add(:kind, :text, null: false)
        add(:status, :text, null: false)
        add(:result, :map)
        add(:wake_at, :utc_datetime_usec)
        add(:completed_at, :utc_datetime_usec)
        timestamps(type: :utc_datetime_usec)
      end

      create_if_not_exists(
        unique_index(
          :mana_workflow_steps,
          [:run_id, :step_key],
          [name: :mana_workflow_steps_run_key_index] ++ table_opts
        )
      )

      :ok
    end

    def down(opts \\ []) do
      prefix = Keyword.get(opts, :prefix)
      table_opts = if(prefix, do: [prefix: prefix], else: [])

      drop_if_exists(table(:mana_workflow_steps, table_opts))
      drop_if_exists(table(:mana_workflow_runs, table_opts))
      :ok
    end
  end
end
