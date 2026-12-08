defmodule __Name__.Moments do
  @moduledoc """
  The backend's Moments: named situations the engine opens and checks. Recipes
  put the backend in place through its own actions; `Moments.App` declares
  what each Moment must hold in the database. There is no app here to report
  a screen, so every check is a backend check.
  """
  def recipes, do: __Name__.Moments.Recipes.__recipes__()
end

defmodule __Name__.Moments.Recipes do
  @moduledoc "Backend situations, served to the engine in development only."
  use Moments.RecipeSet, observe: :observe
  require Ash.Query

  recipe :empty_list, "A fresh list nobody wrote on yet." do
    %{"route" => "/", "fixture" => "list-" <> Ash.UUID.generate()}
  end

  def observe(launch, _projection) do
    list = launch["fixture"]
    notes = __Name__.Notes.Note |> Ash.Query.filter(list == ^list) |> Ash.count!()
    {:ok, %{"fixture" => list, "notes" => notes}}
  end
end

defmodule __Name__.Moments.App do
  @moduledoc "Moments of the backend."
  use Ash.Domain, extensions: [Moments.Extension], validate_config_inclusion?: false

  resources do
  end

  moments do
    route("/")
    # Counterexamples saved by mix mana.explore --save (or moments save) are Moments.
    explorations("priv/moments/explorations")

    field(:notes, 0, min: 0, max: 1000, restore: false)
    field(:fixture, "none", max_length: 80, restore: false)

    moment :notes_empty do
      backend(:empty_list)
      description("A list with nothing on it yet.")
      check(:empty, kind: :backend_equals, field: :notes, equals: 0, match: :fixture)
    end
  end
end
