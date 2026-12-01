defmodule Mana.GatePostgresTest do
  use ExUnit.Case, async: false
  @moduletag :postgres

  setup_all do
    PostgresTest.Harness.start!()
  end

  test "PREPARE validates valid SQL against real Postgres tables and rejects renamed/missing columns" do
    dir = Path.join(System.tmp_dir!(), "mana_gate_pg_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    File.write!(
      Path.join(dir, "queries.ex"),
      """
      defmodule SampleQueries do
        @good_sql "SELECT id, status FROM orders WHERE id = $1"

        def good(id), do: PostgresTest.Repo.query!(@good_sql, [id])
        def bad_col(id), do: PostgresTest.Repo.query!("SELECT nonexistent_col FROM orders WHERE id = $1", [id])
        def bad_table, do: Ecto.Adapters.SQL.query!(PostgresTest.Repo, "SELECT * FROM ghost_table", [])
      end
      """
    )

    result =
      Mana.Gate.run(
        repo: PostgresTest.Repo,
        source_paths: [dir],
        explain?: true
      )

    assert result.status == :failed
    assert result.judges.sql_safety.explain_ran == true
    assert result.judges.sql_safety.static_queries == 3
    assert result.judges.sql_safety.prepared_queries == 1

    messages = Enum.map(result.findings, & &1.message)
    assert Enum.any?(messages, &(&1 =~ "nonexistent_col"))
    assert Enum.any?(messages, &(&1 =~ "ghost_table"))
  end
end
