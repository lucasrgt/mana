defmodule Mana.WorkflowCodecTest do
  use ExUnit.Case, async: true

  alias Mana.Workflow.Codec

  test "encodes JSON-native terms as readable JSON and tuples/atoms/structs via safe ETF" do
    json_env = Codec.encode(%{"email" => "ana@example.com", "count" => 3})
    assert json_env["encoding"] == "json"
    assert Codec.decode(json_env) == %{"email" => "ana@example.com", "count" => 3}

    tuple_env = Codec.encode({:sent, ~U[2026-12-01 12:00:00Z]})
    assert tuple_env["encoding"] == "etf"
    assert Codec.decode(tuple_env) == {:sent, ~U[2026-12-01 12:00:00Z]}
  end
end
