defmodule Mana.Workflow.Context do
  @moduledoc "Runtime context passed to `run/2` inside a `Mana.Workflow` module."

  defstruct [:run_id, :workflow, :repo, :oban, :clock, :queue, :max_attempts]
end

if Code.ensure_loaded?(Oban.Worker) do
  defmodule Mana.Workflow.Worker do
    @moduledoc false
    use Oban.Worker, queue: :workflows, max_attempts: 5

    @impl true
    def perform(%Oban.Job{args: %{"run_id" => run_id} = args}) do
      opts =
        []
        |> maybe_opt(:repo, parse_module(args["repo"]))
        |> maybe_opt(:oban, parse_module(args["oban"]))

      {:ok, _status} = Mana.Workflow.execute(run_id, opts)
      :ok
    end

    defp parse_module(nil), do: nil
    defp parse_module(name) when is_binary(name), do: String.to_existing_atom(name)

    defp maybe_opt(opts, _key, nil), do: opts
    defp maybe_opt(opts, key, value), do: Keyword.put(opts, key, value)
  end
end
