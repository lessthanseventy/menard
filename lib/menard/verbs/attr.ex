defmodule Menard.Verbs.Attr do
  @moduledoc "The `attr` verbs (`Menard.Verbs`): `get`, `set`, `delete`, `list`."

  import Menard.Verbs
  alias Menard.Attr

  @verbs ~w(get set delete list)

  @doc "The noun, as both doors are made from it (`Menard.Verbs.Noun`)."
  @spec noun() :: Menard.Verbs.Noun.t()
  def noun do
    %{
      name: "attr",
      doc: """
      Module attributes — the tables a module keeps at the top (`@hints`, `@colors`, `@panes`), which
      no clause verb reaches because an attribute is not a clause. `verb` is `get`, `set` (replaces the
      value, or adds the attribute above the first definition when missing), `delete` or `list`.
      Addressed by `name`; a name several attributes share (`@doc`/`@impl`/`@spec` repeat per clause)
      is refused with their lines — those belong to the clause verbs.
      """,
      fields: [
        {:version, :string, []},
        {:force, :boolean, []},
        {:verb, :enum, [values: ["get", "set", "delete", "list"], required: true]},
        {:file, :string, [required: true]},
        {:name, :string, []},
        {:value, :string, []},
        {:module, :string, []}
      ],
      cli: %{
        shapes: [
          {"get", [:file, :name]},
          {"list", [:file]},
          {"set", [:file, :name, :value]},
          {"delete", [:file, :name]}
        ]
      }
    }
  end

  @spec run(Menard.Verbs.params()) :: Menard.Verbs.result()
  def run(%{verb: "list"} = p) do
    with :ok <- need(p, [:file], "attr list"),
         {:ok, file} <- resolve(p.file, p),
         {:ok, source} <- read(file),
         found when is_list(found) <- Attr.list(source, module: p[:module]) do
      {:ok, %{attributes: Enum.map(found, fn {name, line} -> "@#{name} (line #{line})" end)}}
    end
  end

  def run(%{verb: "get"} = p) do
    with :ok <- need(p, [:file, :name], "attr get"),
         {:ok, file} <- resolve(p.file, p),
         {:ok, source} <- read(file),
         text when is_binary(text) <- Attr.get(source, p.name, module: p[:module]) do
      {:ok, %{value: text}}
    end
  end

  def run(%{verb: verb} = p) when verb in @verbs do
    with :ok <- need(p, [:file, :name], "attr #{verb}") do
      # the name may come with its `@` or without; the reply names it once either way
      at = "@" <> String.trim_leading(p.name, "@")

      with {:ok, reply} <- edit(p, &"#{verb} #{at} in #{&1}", &change(verb, &1, p)),
           do: {:ok, still_read(reply, verb, p)}
    end
  end

  def run(%{verb: verb}), do: {:error, "attr has no verb #{inspect(verb)}: one of #{Enum.join(@verbs, ", ")}"}
  def run(_params), do: {:error, "attr needs verb: one of #{Enum.join(@verbs, ", ")}"}

  # a deleted attribute that code still reads is nil there: the reply names each read left to fix
  defp still_read(%{changed: [%{file: file}]} = reply, "delete", p) do
    with {:ok, source} <- read(file),
         [_ | _] = lines <- Attr.readers(source, p.name) do
      Map.put(reply, :left, Enum.map(lines, &"@#{String.trim_leading(p.name, "@")} read at line #{&1}"))
    else
      _ -> reply
    end
  end

  defp still_read(reply, _verb, _p), do: reply

  defp change("set", source, p), do: Attr.set(source, p.name, p[:value] || "", module: p[:module])
  defp change("delete", source, p), do: Attr.delete(source, p.name, module: p[:module])
end
