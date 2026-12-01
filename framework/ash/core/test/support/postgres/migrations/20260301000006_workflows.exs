defmodule PostgresTest.Repo.Migrations.Workflows do
  use Ecto.Migration

  def up, do: Mana.Workflow.Migration.up()
  def down, do: Mana.Workflow.Migration.down()
end
