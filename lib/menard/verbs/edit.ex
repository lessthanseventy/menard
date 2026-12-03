defmodule Menard.Verbs.Edit do
  @moduledoc """
  The `edit` verb (`Menard.Verbs`): `edits`, each `{file, old, new, all?}`, made in one call by
  `Menard.Edit`, all written or none; `then` runs a `run` verb after (`test`, `check`, `compile`)
  and puts its answer in the reply's `run`; `no_format` writes the files as patched, unformatted.
  """

  import Menard.Verbs

  @doc "The noun, as both doors are made from it (`Menard.Verbs.Noun`)."
  @spec noun() :: Menard.Verbs.Noun.t()
  def noun do
    %{
      name: "edit",
      usage:
        "mix menard.edit [--then test [FILE…]|check|compile] [--all] [--append] [--no-format] [--show] [--retry N] BLOCKS   (BLOCKS of `-` reads stdin)\n" <>
          "       a block: FILE, `<<<<<<< SEARCH`, the text to find, `=======`, the text to put there, `>>>>>>> REPLACE`",
      doc: """
      Replace text, several times and in several files, in ONE call: what you would write a
      script for (`s.replace(old, new)`, file after file). `edits` is a list of `{file, old,
      new}`: `old` is text found exactly once in the file, as the edits before it in the list
      left it; `all: true` takes every occurrence; an empty `old` makes a new file of `new`, and with
      `append: true` adds `new` at the end of a file that is there. A text
      that is not there, or is there twice, refuses the whole call and says which: nothing is
      written unless all of it is. Elixir is parse-checked, and every file formatted with its
      project's formatter: the reply says what the formatter changed, and nothing of what you
      wrote. Nix, shell, Lua, Zig, TypeScript, JavaScript, JSON, TOML, YAML, GDScript, Python, Go,
      Rust and C# are parse-checked too, formatted if already in their formatter's style, and (Nix,
      bash, TypeScript, JavaScript, JSON, GDScript, Python, Zig) linted on the lines changed
      (`lint` in the reply). `then` runs `test` (the tests of what it changed, or `test FILE…` those files), `check`
      or `compile` after, its answer in `run`, and credo's findings on the lines changed in `credo`.
      `no_format: true` writes the files as you patched them, no formatter run, for a file whose
      lines must stay where they are.
      """,
      deadline: 600_000,
      fields: [
        {:edits,
         {:list,
          %{
            file: {:required, :string},
            old: {:required, :string},
            new: {:required, :string},
            all: :boolean,
            append: :boolean
          }}, [required: true]},
        {:then, :string, []},
        {:no_format, :boolean, []}
      ]
    }
  end

  @spec run(Menard.Verbs.params()) :: Menard.Verbs.result()

  def run(p) do
    with :ok <- need(p, [:edits], "edit"),
         {:ok, edits} <- edits(p.edits, p),
         {:ok, reply} <-
           Menard.Edit.run(edits, root: p[:root] || Menard.caller_dir(), format: p[:no_format] != true) do
      files = Enum.map_join(reply.changed, ", ", &Path.basename(&1.file))
      did = "edit #{files}: #{reply.replacements} replacement#{if reply.replacements != 1, do: "s"}"
      {:ok, Map.put(reply, :did, did)}
    end
  end

  defp edits(edits, p) do
    Enum.reduce_while(List.wrap(edits), {:ok, []}, fn edit, {:ok, done} ->
      with {:ok, %{file: file} = edit} <- one(edit),
           {:ok, path} <- resolve(file, p) do
        {:cont, {:ok, done ++ [%{edit | file: path}]}}
      else
        {:error, why} -> {:halt, {:error, why}}
      end
    end)
  end

  defp one(%{} = edit) do
    edit = Map.new(edit, fn {key, value} -> {to_string(key), value} end)

    case edit do
      %{"file" => file, "old" => old, "new" => new}
      when is_binary(file) and is_binary(old) and is_binary(new) ->
        {:ok, %{file: file, old: old, new: new, all: edit["all"] == true, append: edit["append"] == true}}

      _ ->
        {:error, "an edit is {file, old, new}, each a string, got #{inspect(edit)}"}
    end
  end

  defp one(other), do: {:error, "an edit is {file, old, new}, got #{inspect(other)}"}
end
