defmodule Menard.Verbs.Noun do
  @moduledoc """
  A noun, declared once: every `Menard.Verbs.<Noun>` answers `noun/0`, and both doors are made
  from it. The MCP tool is its `doc` and `fields` (`lib/menard/mcp/tools.ex`); the mix task is its
  `cli` (`lib/mix/tasks/menard.ex`, `Menard.CLI.run/2`), where it has one. A field added to a
  noun is added here and nowhere else.

      %{
        name: "attr",
        doc: "what an agent reads before its first call",
        fields: [{:verb, :enum, values: ~w(get set), required: true}, {:file, :string, []}],
        deadline: 90_000,
        cli: %{
          shapes: [{"get", [:file, :name]}, {"set", [:file, :name, :value]}],
          flags: [tag: {:keep, :tag}],
          stdin: [:code],
          text: &Menard.Verbs.Attr.text/2
        }
      }

  A field is `{name, type, opts}` as the MCP schema takes it. A shape is a verb (nil for a noun
  with none) and the arguments that follow it, in order: a field, `{:optional, field}` last,
  `{:rest, field}` for every argument left, or `{:each, field}` for a call per argument left (every
  one that succeeds is answered, then the failures are raised). Every field is also a flag
  (`--name-arity`), its type the field's; `flags` names the ones that differ, `flag: {type, field}`.
  `stdin` lists the fields that read stdin when given as `-`. `text` is the reply as lines for a
  reader, given the reply and the call's params: what the task prints unless `--json` asks for the
  map. A noun with a hand-written mix task has no `cli`; its `usage`
  (the text `--help` lists as `calls:` and the task raises on a call it does not take) is the one
  place its flags are named.
  """

  alias Menard.Verbs

  @type field :: {atom(), atom() | tuple(), keyword()}
  @type shape :: {String.t() | nil, [atom() | {:optional, atom()} | {:rest, atom()} | {:each, atom()}]}
  @type t :: %{
          required(:name) => String.t(),
          required(:doc) => String.t(),
          required(:fields) => [field()],
          optional(:deadline) => pos_integer(),
          optional(:usage) => String.t(),
          optional(:cli) => %{
            required(:shapes) => [shape()],
            optional(:flags) => keyword(),
            optional(:stdin) => [atom()],
            optional(:text) => (map(), Verbs.params() -> String.t())
          }
        }

  # an edit takes seconds; `run` and `deps` wait on a host's test suite or a fetch
  @deadline 90_000

  # the nouns that write, as the format hook matches them (hooks/hooks.json), and what their `then`
  # runs after: a test added with `block add` was run by a second call, as an edit's need not be
  @writing ~w(edit write rename clause stmt directive attr block module deps)
  @thens ~w(test check compile)
  @then_doc "\n`then` runs `test` (the tests of what it wrote, or `test FILE…` those files), `check` or `compile` after, its answer in `run`.\n"
  # `deps` answers as a run does: `ok` and what the fetch said
  @reply_doc "\nThe reply is `did` and `changed`: each file written, with its `stages` and the `version` to pass back on the next write to that file.\n"

  @doc "Every noun's verb module, in the order the MCP door lists its tools."
  @spec modules() :: [module()]
  def modules do
    [
      Verbs.Edit,
      Verbs.Write,
      Verbs.Rename,
      Verbs.Clause,
      Verbs.Stmt,
      Verbs.Directive,
      Verbs.Attr,
      Verbs.Block,
      Verbs.Module,
      Verbs.Deps,
      Verbs.Outline,
      Verbs.Find,
      Verbs.Git,
      Verbs.Run,
      Verbs.Mutate,
      Verbs.Hook
    ]
  end

  @doc """
  The noun `verbs` declares. The doors are made from it while menard compiles, in an order the
  compiler chooses: asked of a module not compiled yet, `noun/0` was undefined, and a fresh
  checkout built or did not by that order. So the module is waited for first.
  """
  @spec of(module()) :: t()
  def of(verbs) do
    Code.ensure_compiled!(verbs)
    noun = verbs.noun()

    noun =
      if noun.name in (@writing -- ["deps"]), do: %{noun | doc: noun.doc <> @reply_doc}, else: noun

    if noun.name in @writing and not Enum.any?(noun.fields, &(elem(&1, 0) == :then)),
      do: %{noun | fields: noun.fields ++ [{:then, :string, []}], doc: noun.doc <> @then_doc},
      else: noun
  end

  @doc "The nouns that write: what the format hook matches of menard's own tools (hooks/hooks.json)."
  @spec writing() :: [String.t()]
  def writing, do: @writing

  @doc "What a writing verb's `then` runs after it (`Menard.Verbs.call/2`)."
  @spec thens() :: [String.t()]
  def thens, do: @thens

  @doc "The ms a door waits for the noun's verbs."
  @spec deadline(t()) :: pos_integer()
  def deadline(noun), do: Map.get(noun, :deadline, @deadline)

  @doc "The noun's flags as `OptionParser` takes them, and the field each one fills."
  @spec flags(t()) :: [{atom(), {atom(), atom()}}]
  def flags(%{fields: fields} = noun) do
    named = get_in(noun, [:cli, :flags]) || []
    taken = for {_flag, {_type, field}} <- named, do: field

    typed =
      for {name, type, _opts} <- fields, name != :verb, name not in taken, do: {name, {flag_type(type), name}}

    typed ++ named
  end

  @doc "The usage line of each shape, and the flags every one takes."
  @spec usage(t()) :: String.t()
  def usage(%{name: name, cli: %{shapes: shapes}} = noun) do
    lines =
      for {verb, args} <- shapes do
        # a verb by the one name both doors give it: the CLI's `insert-after` was taken to MCP,
        # which refused it
        Enum.join(
          ["mix menard.#{name}"] ++ List.wrap(verb && to_string(verb)) ++ Enum.map(args, &label/1),
          " "
        )
      end

    flags = Enum.map_join(flags(noun), " ", fn {flag, _} -> "--" <> dashed(flag) end)
    Enum.join(lines, "\n       ") <> "\n       flags: " <> flags
  end

  defp label({:optional, field}), do: "[#{label(field)}]"
  defp label({:rest, field}), do: label(field) <> "..."
  defp label({:each, field}), do: label(field) <> "..."
  defp label(:name_arity), do: "name/arity"
  defp label(field), do: field |> to_string() |> String.upcase()

  defp dashed(name), do: name |> to_string() |> String.replace("_", "-")

  defp flag_type(type) when type in [:boolean, :integer], do: type
  defp flag_type({:list, _of}), do: :keep
  defp flag_type(_text), do: :string
end
