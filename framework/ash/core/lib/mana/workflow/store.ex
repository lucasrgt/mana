defmodule Mana.Workflow.Codec do
  @moduledoc false

  @doc "Encodes an arbitrary Elixir term into a JSONB-storable envelope."
  def encode(term) do
    if json_native?(term) do
      %{"v" => 1, "encoding" => "json", "value" => term}
    else
      %{
        "v" => 1,
        "encoding" => "etf",
        "value" => term |> :erlang.term_to_binary() |> Base.encode64()
      }
    end
  end

  @doc "Decodes a stored step/output envelope back into its Elixir term."
  def decode(nil), do: nil
  def decode(%{"encoding" => "json", "value" => value}), do: value

  def decode(%{"encoding" => "etf", "value" => encoded}) when is_binary(encoded) do
    encoded |> Base.decode64!() |> :erlang.binary_to_term([:safe])
  end

  def decode(other), do: other

  defp json_native?(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: true
  defp json_native?(list) when is_list(list), do: Enum.all?(list, &json_native?/1)

  defp json_native?(%{} = map) when not is_struct(map) do
    Enum.all?(map, fn {k, v} -> is_binary(k) and json_native?(v) end)
  end

  defp json_native?(_), do: false
end

if Code.ensure_loaded?(Ecto.Schema) do
  defmodule Mana.Workflow.Run do
    @moduledoc false
    use Ecto.Schema

    @primary_key {:id, :binary_id, autogenerate: false}
    @foreign_key_type :binary_id
    schema "mana_workflow_runs" do
      field(:workflow, :string)
      field(:idempotency_key, :string)
      field(:status, :string, default: "running")
      field(:input, :map, default: %{})
      field(:output, :map)
      field(:error, :map)
      field(:waiting_event, :string)
      field(:wake_at, :utc_datetime_usec)
      field(:attempts, :integer, default: 0)
      field(:completed_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end
  end

  defmodule Mana.Workflow.Step do
    @moduledoc false
    use Ecto.Schema

    @primary_key {:id, :binary_id, autogenerate: false}
    @foreign_key_type :binary_id
    schema "mana_workflow_steps" do
      field(:run_id, :binary_id)
      field(:step_key, :string)
      field(:kind, :string)
      field(:status, :string)
      field(:result, :map)
      field(:wake_at, :utc_datetime_usec)
      field(:completed_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end
  end
end
