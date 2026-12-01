defmodule ManaLint.Check.RawSqlInterpolationTest do
  use Credo.Test.Case

  alias ManaLint.Check.RawSqlInterpolation, as: Check

  test "flags string interpolation and <> concatenation in Repo.query and SQL.query" do
    """
    defmodule App.Reports do
      alias App.Repo
      alias Ecto.Adapters.SQL

      def by_id(id), do: Repo.query!("SELECT * FROM orders WHERE id = '\#{id}'")
      def by_slug(slug), do: SQL.query(Repo, "SELECT * FROM orders WHERE slug = " <> slug, [])
      def frag(col), do: fragment("LOWER(\#{col}) = ?", "x")
    end
    """
    |> to_source_file()
    |> run_check(Check)
    |> assert_issues(fn issues ->
      assert length(issues) == 3
    end)
  end

  test "allows literal parameterized SQL strings" do
    """
    defmodule App.Reports do
      alias App.Repo
      alias Ecto.Adapters.SQL

      def by_id(id), do: Repo.query!("SELECT * FROM orders WHERE id = $1", [id])
      def probe, do: SQL.query(Repo, "SELECT 1", [])
      def frag(val), do: fragment("unaccent(?) ILIKE unaccent(?)", val, val)
    end
    """
    |> to_source_file()
    |> run_check(Check)
    |> refute_issues()
  end

  test "ignores tests and migrations" do
    """
    defmodule App.Repo.Migrations.Init do
      def up, do: App.Repo.query!("DROP TABLE \#{table()}")
      defp table, do: "old"
    end
    """
    |> to_source_file("priv/repo/migrations/20260101_init.exs")
    |> run_check(Check)
    |> refute_issues()
  end
end
