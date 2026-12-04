defmodule Menard.CLI do
  @moduledoc """
  What every `mix menard.*` task shares once it has turned its argv into a verb's params
  (`Menard.Verbs`): the reply printed as one JSON line on stdout, the reason raised as the task's
  error, so a caller reads one line and gates on the exit status. Only a door prints or raises.
  """

  alias Menard.Verbs.Help
  alias Menard.Verbs.Noun

  @doc """
  A verb's result as the CLI's answer: `{:ok, reply}` is one JSON line; `{:error, reason}` is the
  `Mix.raise`. A write that could not be formatted says so on stderr too — the reply carries it,
  and a reader of the exit status alone would take it for clean.
  """
  @spec answer(Menard.Verbs.result()) :: map()
  @spec answer(Menard.Verbs.result(), boolean()) :: map()
  def answer(result, json \\ true)

  # A read of code is the code, under one line naming where it is, not JSON-escaped. `--json` is
  # the map, as for any reply.
  def answer({:ok, %{code: code} = reply}, false) when not is_map_key(reply, :changed) do
    Mix.shell().info(where(reply) <> code)
    reply
  end

  def answer({:ok, %{functions: [%{code: _} | _] = functions} = reply}, false) do
    Mix.shell().info(Enum.map_join(functions, "\n\n", &(where(Map.put(&1, :file, reply[:file])) <> &1.code)))
    reply
  end

  def answer({:ok, reply}, _json) do
    Mix.shell().info(Menard.encode(reply))
    for %{unformatted: reason} <- List.wrap(reply[:changed]), do: Mix.shell().error("menard: " <> reason)
    # a write's `then` that is red: `menard edit --then check … && git commit` committed on it
    red = Enum.filter(List.wrap(reply[:run]), &match?(%{ok: false}, &1))

    if red != [] do
      Mix.shell().error("menard: the then run is red (exit #{hd(red)[:exit] || 1}): #{why_red(hd(red))}")
      exit({:shutdown, 1})
    end

    reply
  end

  def answer({:error, reason}, _json), do: Mix.raise(reason)

  @doc """
  A successful write's reply as one line (files, replacements, what its `then` run said), or nil
  when the reply holds news the line would lose: a stage that rewrote what was sent, a note
  (`moved`, `lint`, `unformatted`, …), credo's findings, or a run that is not plain green.
  """
  @spec summary(map()) :: String.t() | nil
  def summary(%{changed: [_ | _] = changed, replacements: n} = reply) do
    runs = List.wrap(reply[:run])

    if Enum.all?(changed, &plain_file?/1) and Enum.all?(runs, &plain_run?/1) and
         Map.keys(reply) -- [:did, :changed, :replacements, :run] == [] do
      files = Enum.map_join(changed, ", ", &Path.basename(&1.file))
      verb = with [_, v] <- Regex.run(~r/then run (\w+)$/, reply.did), do: v

      ["edit #{files}: #{n} replacement#{if n != 1, do: "s"}" | Enum.map(runs, &run_words(&1, verb))]
      |> Enum.join("; ")
    end
  end

  def summary(_reply), do: nil

  @doc "`answer/1`, and a failing exit when the reply's `ok` is false — the way `run` and `deps` gate."
  @spec finish(Menard.Verbs.result()) :: map()
  def finish(result) do
    reply = answer(result)
    # a reply read back from JSON (`run last`'s stored one) has string keys
    if reply[:ok] == false or reply["ok"] == false, do: exit({:shutdown, 1})
    reply
  end

  @doc """
  A noun's mix task (`Menard.Verbs.Noun`): `argv` read by the noun's `cli`, its verb run, the
  result answered: as the noun's `text` where it has one and `--json` is not given, else as
  `answer/2`. An argv no shape takes raises the usage, made from the same shapes.
  """
  @spec run(module(), [String.t()]) :: map() | :ok
  def run(verbs, argv) do
    # anywhere before `--`: past it, `--help` is CODE or an argument
    if Enum.any?(Enum.take_while(argv, &(&1 != "--")), &(&1 in ["--help", "-h"])),
      do: help(to_string(Noun.of(verbs).name)),
      else: run_verb(verbs, argv)
  end

  @doc "A verb's help, printed: what `mix menard.VERB --help` answers, where no launcher turns it into `help VERB`."
  @spec help(String.t()) :: :ok
  def help(verb) do
    {:ok, %{text: text}} = Help.run(%{verb: verb})
    Mix.shell().info(String.trim_trailing(text))
  end

  @doc "The usage line, raised: a call the verbs do not take."
  @spec usage(String.t()) :: no_return()
  def usage(text), do: Mix.raise("usage: " <> as_run(text))

  @doc "Each `mix menard.VERB` of `text` as the verb is run here (`Menard.command/1`)."
  @spec as_run(String.t()) :: String.t()
  def as_run(text), do: Regex.replace(~r/mix menard\.(\w+)/, text, fn _all, verb -> Menard.command(verb) end)

  @doc """
  The flags and arguments of `argv`, or the usage raised for any flag the verb cannot read: an unknown
  one, or one whose value is missing or starts with `-` (`--flag=VALUE`, or CODE after `--`). Dropped
  silently, `--label "--x"` wrote a test with no name and answered as a success.
  """
  @spec options([String.t()], keyword()) :: {keyword(), [String.t()]}
  def options(argv, strict) do
    case OptionParser.parse(argv, strict: strict) do
      {flags, args, []} ->
        {flags, args}

      {_flags, _args, invalid} ->
        named = Enum.map_join(invalid, ", ", fn {flag, _value} -> flag end)

        known =
          Enum.map_join(strict, " ", fn {name, _type} -> "--" <> String.replace(to_string(name), "_", "-") end)

        usage(
          "cannot read #{named}: a flag this verb does not take, or its value is missing or starts with -. " <>
            "A flag's value that starts with - goes as --flag=VALUE; CODE or an argument that does goes " <>
            "after --. This verb takes: #{known}"
        )
    end
  end

  @doc "The two doors spelled verbs differently, the CLI with dashes: both spellings work everywhere."
  @spec verb(String.t()) :: String.t()
  def verb(verb), do: String.replace(verb, "-", "_")

  @doc "CODE from stdin (`-`), for a module no shell quoting carries intact; an empty stdin is a pipe that lost its input, not code."
  @spec stdin(String.t(), String.t()) :: String.t()
  def stdin("-", what) do
    case IO.read(:stdio, :eof) do
      text when is_binary(text) and text != "" -> text
      _empty -> Mix.raise("#{what}: stdin was empty — nothing written")
    end
  end

  def stdin(code, _what), do: code

  # a flag fills its field; one that repeats (`--tag a --tag b`) fills it with every value
  defp flagged(given, flags) do
    Map.new(flags, fn
      {flag, {:keep, field}} -> {field, Keyword.get_values(given, flag)}
      {flag, {_type, field}} -> {field, given[flag]}
    end)
    |> Map.reject(fn {_field, value} -> value in [nil, []] end)
  end

  # the first shape of the verb that takes the arguments, as the params they fill. A field given as
  # a flag (`write FILE --code CODE`: the usage lists every field among the flags) is not waited
  # for among the arguments
  defp shaped(shapes, args, named) do
    Enum.find_value(shapes, fn
      {nil, fields} ->
        fill(unnamed(fields, named), args, %{})

      {verb, fields} ->
        if verb == verb(List.first(args) || ""), do: fill(unnamed(fields, named), tl(args), %{verb: verb})
    end)
  end

  defp unnamed(fields, named) do
    Enum.reject(fields, fn
      {_kind, field} -> field in named
      field -> field in named
    end)
  end

  defp fill([], [], params), do: params
  # trailing optionals, each taken by the next argument while there is one (`clause get FILE:LINE`)
  defp fill([{:optional, _field} | fields], [], params), do: fill(fields, [], params)

  defp fill([{:optional, field} | fields], [arg | args], params),
    do: fill(fields, args, Map.put(params, field, arg))

  defp fill([{:rest, field}], [_ | _] = args, params), do: Map.put(params, field, args)
  defp fill([{:each, field}], [_ | _] = args, params), do: for(arg <- args, do: Map.put(params, field, arg))

  defp fill([field | fields], [arg | args], params) when is_atom(field),
    do: fill(fields, args, Map.put(params, field, arg))

  defp fill(_fields, _args, _params), do: nil

  defp from_stdin(params, noun) do
    for field <- get_in(noun, [:cli, :stdin]) || [], is_map_key(params, field), reduce: params do
      params -> Map.update!(params, field, &stdin(&1, "menard.#{noun.name}"))
    end
  end

  defp where(%{lines: [a, b]} = reply), do: "#{reply[:file]} L#{a}-#{b}\n"
  defp where(%{lines: {a, b}} = reply), do: "#{reply[:file]} L#{a}-#{b}\n"
  defp where(%{file: file}), do: file <> "\n"
  defp where(_reply), do: ""

  # what the call had, under the shapes it did not fit: usage lines alone say nothing of the one
  # argument too many (`--then test FILE`, which is edit's, after a clause verb)
  defp given([]), do: "\n  given: no arguments"

  defp given([verb | rest]),
    do: "\n  given: #{verb}, then #{length(rest)} arguments, the last #{inspect_last(rest)}"

  defp inspect_last([]), do: "none"
  defp inspect_last(rest), do: List.last(rest)

  defp run_verb(verbs, argv) do
    # `--json`: the reply as the map, where a read of code is otherwise printed as code
    {json, argv} = {"--json" in argv, argv -- ["--json"]}
    noun = Noun.of(verbs)
    flags = Noun.flags(noun)
    {given, args} = options(argv, for({flag, {type, _field}} <- flags, do: {flag, type}))
    named = flagged(given, flags)

    case shaped(noun.cli.shapes, args, Map.keys(named)) do
      nil ->
        usage(Noun.usage(noun) <> given(args))

      %{} = params ->
        params = from_stdin(Map.merge(named, params), noun)
        said(noun, Menard.Verbs.call(verbs, params), params, json)

      each ->
        each(verbs, noun, Enum.map(each, &Map.merge(named, &1)), json)
    end
  end

  # a call each: every one that succeeds is answered, or a caller going by the exit status took a
  # file it never got for one with nothing in it
  defp each(verbs, noun, calls, json) do
    answered =
      for params <- calls do
        with {:ok, _reply} = ok <- Menard.Verbs.call(verbs, params), do: said(noun, ok, params, json)
      end

    case for({:error, reason} <- answered, do: reason) do
      [] -> :ok
      reasons -> Mix.raise(Enum.join(reasons, "\n"))
    end
  end

  defp said(%{cli: %{text: text}}, {:ok, reply}, params, false) do
    Mix.shell().info(text.(reply, params))
    reply
  end

  defp said(_noun, result, _params, json), do: answer(result, json)

  defp why_red(%{failures: [%{message: message} | _]}), do: message |> String.split("\n") |> hd()
  defp why_red(%{tail: tail}) when tail != "", do: tail |> String.split("\n", trim: true) |> List.last()
  defp why_red(run), do: "no failure parsed" <> if(run[:log], do: ", its log is #{run.log}", else: "")

  defp plain_file?(entry), do: Map.keys(entry) -- [:file, :version, :stages] == [] and entry.stages == []

  defp plain_run?(%{ok: true} = run), do: not is_map_key(run, :skipped)
  defp plain_run?(_run), do: false

  defp run_words(%{tests: tests}, verb), do: "#{verb || "test"} ok, #{tests} test#{if tests != 1, do: "s"}"
  defp run_words(_run, verb), do: "#{verb || "run"} ok"
end
