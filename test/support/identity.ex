defmodule Menard.Test.Identity do
  @moduledoc false
  # The identity oracle: an edit that writes back what is already there must leave the file as it
  # was. Shared by the identity test (this repo, every run) and the hex corpus benchmark (real
  # packages, on demand). It shares no code with what it checks: its own slice, its own heads.

  alias Menard.{Attr, Block, Clause, Move, Stmt, Tree}

  @kinds [:def, :defp, :defmacro, :defmacrop]
  @checks [:clause, :attr, :block, :stmt, :insert_delete, :move_back]
  @probe "defp menard_identity_probe, do: :probe"
  @probe_module "defmodule Menard.IdentityProbe do\nend\n"

  def checks, do: @checks

  @doc """
  Every identity edit of `check` on `source`, as `{label, outcome}`: `:same` (byte for byte),
  `:formatted` (different bytes that format the same), `:changed` (a miss), `:refused`, or
  `:skipped` (a move that carried something along, which a move back does not undo).
  """
  def run(source, check, opts \\ []) do
    formatted = formatted(source)
    for {label, out} <- outs(source, check, opts), do: {label, outcome(out, source, formatted)}
  end

  @doc "The edits of `check` that changed the file, each with the hunks it changed: what a miss was."
  def changes(source, check) do
    formatted = formatted(source)

    for {label, out} <- outs(source, check, []),
        outcome(out, source, formatted) == :changed,
        do: {label, Menard.Diff.hunks(source, out)}
  end

  @doc "The edits of `check` that changed the file."
  def misses(source, check, opts \\ []), do: for({label, :changed} <- run(source, check, opts), do: label)

  # A refusal is not a miss (an ambiguous head, a name two modules share); a changed file is.
  # Bytes first — formatting both sides is the slow part, and most writes are byte-identical. The
  # source's own format is the same for every edit of it, so it is made once, and only if needed:
  # made per edit, it was most of the hex corpus benchmark's time.
  defp outcome(:skipped, _source, _formatted), do: :skipped
  defp outcome(out, _source, _formatted) when not is_binary(out), do: :refused
  defp outcome(source, source, _formatted), do: :same
  defp outcome(out, _source, formatted), do: if(fmt(out) == formatted.(), do: :formatted, else: :changed)

  defp formatted(source) do
    key = {__MODULE__, :erlang.phash2(source)}

    fn ->
      case Process.get(key) do
        nil -> tap(fmt(source), &Process.put(key, &1))
        cached -> cached
      end
    end
  end

  defp fmt(source) do
    source |> Code.format_string!(line_length: 110) |> IO.iodata_to_binary()
  rescue
    _unparseable -> :unparseable
  end

  defp modules(source) do
    {:ok, ast} = Sourceror.parse_string(source)
    Tree.modules(ast)
  end

  # nil where Sourceror has no range for the node (seen in credo): the oracle cannot say what is
  # there, so it makes no edit, rather than a crash that hides every other edit in the file
  defp slice(source, node) do
    case Sourceror.get_range(node) do
      %{start: start, end: [line: b, column: cb]} ->
        {a, ca} = first_position(node, {start[:line], start[:column]})
        slice(source, a, ca, b, sigil_end(node, source, a, ca, b, cb))

      nil ->
        nil
    end
  end

  # Sourceror's end of a sigil leaves out one character per escaped delimiter in it (`~r/a\/b/` ends
  # before `b/`), so a one-line sigil is read to its closing delimiter and modifiers from the source
  defp sigil_end({sigil, meta, _}, source, line, col, line, cb) when is_atom(sigil) do
    delimiter = meta[:delimiter]

    with true <- String.starts_with?(Atom.to_string(sigil), "sigil_"),
         true <- delimiter in ~w(/ | " ' !),
         d = Regex.escape(delimiter),
         [text] <- Regex.run(~r/^~[a-zA-Z]+#{d}(?:\\.|[^\\#{d}])*#{d}[a-zA-Z]*/, line_from(source, line, col)) do
      # Sourceror only ever ends short: a delimiter inside an interpolation stops the regex early
      max(col + String.length(text), cb)
    else
      _ -> cb
    end
  end

  defp sigil_end(_node, _source, _line, _col, _b, cb), do: cb

  defp line_from(source, line, col),
    do: source |> String.split("\n") |> Enum.at(line - 1, "") |> String.slice((col - 1)..-1//1)

  # Sourceror starts `x not in y` at `not` and `__MODULE__.A.f()` after `__MODULE__`; where a node
  # inside says it begins earlier, it does
  defp first_position(node, earliest) do
    node
    |> Macro.prewalker()
    |> Enum.reduce(earliest, fn
      {_, meta, _}, acc when is_list(meta) ->
        here = {meta[:line], meta[:column]}
        if is_integer(elem(here, 0)) and is_integer(elem(here, 1)) and here < acc, do: here, else: acc

      _, acc ->
        acc
    end)
  end

  defp slice(source, a, ca, b, cb) do
    last_line = source |> String.split("\n") |> Enum.at(b - 1, "")

    # Sourceror's end is off on a line-closing node: past the line after a literal, inside the
    # quotes of an interpolated heredoc
    cb =
      case Regex.run(~r/^\s*"""/, last_line) do
        # the closing quotes, or past them when the node goes on: `raise(E, """ … """)` ends after `)`
        [closing] -> cb |> max(String.length(closing) + 1) |> min(String.length(last_line) + 1)
        nil -> min(cb, String.length(last_line) + 1)
      end

    case source |> String.split("\n") |> Enum.slice((a - 1)..(b - 1)) do
      [one] ->
        String.slice(one, ca - 1, cb - ca)

      [first | rest] ->
        {mid, [last]} = Enum.split(rest, -1)
        Enum.join([String.slice(first, (ca - 1)..-1//1) | mid] ++ [String.slice(last, 0, cb - 1)], "\n")
    end
  end

  defp head_of({:when, _, [call, guard]}) do
    {name, arity, args} = head_of(call)
    {name, arity, args <> " when " <> Sourceror.to_string(guard)}
  end

  defp head_of({name, _, args}) when is_list(args),
    do: {name, length(args), Enum.map_join(args, ", ", &Sourceror.to_string/1)}

  defp head_of({name, _, _}), do: {name, 0, ""}

  # Each edit's output is judged (`seen`) as it is made, and only the verdict kept: 635 copies of
  # clause.ex held to the end made every GC sweep the parse cache's AST again, twice the time.
  defp edits(source, :clause) do
    for {mod, node} <- modules(source),
        {kind, meta, [head, [{_do, body} | _]]} <- Tree.module_body(node),
        kind in @kinds and meta[:do] != nil,
        text = slice(source, body),
        is_binary(text) do
      {name, arity, args} = head_of(head)

      {"#{mod}.#{name}/#{arity} `#{args}`",
       fn -> Clause.replace_body(source, "#{mod}.#{name}/#{arity}", args, text) end}
    end
  end

  defp edits(source, :attr) do
    for {mod, node} <- modules(source),
        # a module the verbs refuse (defined twice) has nothing to list
        listed = Attr.list(source, module: mod),
        is_list(listed),
        # a name set more than once is refused by `set` — the clause verbs own those
        {name, 1} <- Enum.frequencies_by(listed, &elem(&1, 0)),
        {:@, _, [{^name, _, [value]}]} <- Tree.module_body(node),
        text = slice(source, value),
        is_binary(text) do
      {"#{mod} @#{name}", fn -> Attr.set(source, name, text, module: mod) end}
    end
  end

  defp edits(source, :block) do
    for {mod, _node} <- modules(source),
        listed = Block.list(source, module: mod),
        is_list(listed),
        {name, label, _line} <- listed,
        body = Block.get(source, name, module: mod, label: label),
        is_binary(body) do
      {"#{mod} #{name} #{inspect(label)}",
       fn -> Block.replace(source, name, body, module: mod, label: label) end}
    end
  end

  defp edits(source, :stmt) do
    for {mod, node} <- modules(source),
        {kind, _meta, [head | _]} <- Tree.module_body(node),
        kind in @kinds,
        {name, arity, args} = head_of(head),
        na = "#{mod}.#{name}/#{arity}",
        statements = Stmt.list(source, na, args),
        is_list(statements),
        text <- Enum.uniq(statements) do
      {"#{na} `#{String.slice(text, 0, 50)}`", fn -> Stmt.replace(source, na, args, text, text) end}
    end
  end

  # A new function after each clause, then deleted again: where the insert puts its blank lines and
  # the delete takes them back must agree, whatever sits around the clause.
  defp edits(source, :insert_delete) do
    for {mod, node} <- modules(source),
        {kind, _meta, [head | _]} <- Tree.module_body(node),
        kind in @kinds,
        {name, arity, args} = head_of(head),
        na = "#{mod}.#{name}/#{arity}" do
      {"#{na} `#{String.slice(args, 0, 50)}`",
       fn ->
         with out when is_binary(out) <- Clause.insert_after(source, na, args, @probe),
              do: Clause.delete(out, "#{mod}.menard_identity_probe/0", "")
       end}
    end
  end

  # A function moved to another module and moved back.
  defp edits(source, :move_back) do
    for {mod, node} <- modules(source),
        {kind, _meta, [head | _]} <- Tree.module_body(node),
        kind in @kinds,
        {name, arity, _args} = head_of(head),
        na = "#{mod}.#{name}/#{arity}" do
      {na,
       fn ->
         with {:ok, there} <- Move.plan(source, @probe_module, [na], module: "Menard.IdentityProbe"),
              :clean <- clean?(there.report),
              # the probe holds one module, so the function is named bare there
              {:ok, back} <- Move.plan(there.dest, there.source, ["#{name}/#{arity}"], module: mod) do
           same_but_placed(source, back, {mod, name, arity})
         end
       end}
    end
    # a function's clauses all move together: one entry each
    |> Enum.uniq_by(&elem(&1, 0))
  end

  # A move puts the function where its module's rule says (after the last public or private one),
  # not where it was, so the file is compared in two parts, each byte for byte: what is left with
  # the function's lines (its attributes and comments too) cut out of both, and those lines
  # themselves. The probe must be as it was made: nothing left behind in it. The lines are found
  # here, from Sourceror's ranges, not by the clause verbs the move itself runs on.
  defp same_but_placed(source, %{dest: out, source: probe}, {mod, name, arity}) do
    with true <- probe == @probe_module,
         {rest, own, was} <- own_lines(source, mod, name, arity),
         {^rest, ^own, now} <- own_lines(out, mod, name, arity),
         true <- length(was) == length(now),
         true <- Enum.zip(was, now) |> Enum.all?(fn {w, n} -> not w.above or n.above end),
         true <- Enum.zip(was, now) |> Enum.all?(fn {w, n} -> not w.below or n.below end) do
      source
    else
      _different -> out
    end
  end

  # {the file without the function, the function's lines, how each group of clauses sits}: each
  # clause with the attributes written right above it and the comment lines above those. The rest
  # has its blank lines normalised (a run is one; none under a `do` or over an `end`), as where the
  # function was leaves a gap the move closes its own way; what the function sat against is
  # compared on its own: where it had a blank line above or under it, it must again.
  defp own_lines(source, mod, name, arity) do
    lines = String.split(source, "\n")
    {_, node} = Enum.find(modules(source), fn {m, _} -> m == mod end)
    body = Tree.module_body(node)

    spans =
      for {{kind, _meta, [head | _]} = clause, i} <- Enum.with_index(body),
          kind in @kinds,
          {^name, ^arity, _args} <- [head_of(head)],
          %{start: [line: from, column: _], end: [line: to, column: _]} <- [Sourceror.get_range(clause)] do
        first = body |> Enum.take(i) |> Enum.reverse() |> attributes_from(from)
        {comments_from(lines, first), to}
      end

    # clauses written one under the other are one group
    groups =
      Enum.reduce(spans, [], fn
        {a, b}, [{pa, pb} | more] when a <= pb + 1 -> [{pa, max(b, pb)} | more]
        span, acc -> [span | acc]
      end)
      |> Enum.reverse()

    dropped = MapSet.new(Enum.flat_map(groups, fn {a, b} -> Enum.to_list((a - 1)..(b - 1)) end))
    rest = for {line, i} <- Enum.with_index(lines), not MapSet.member?(dropped, i), do: line

    sits =
      for {a, b} <- groups do
        above = if a >= 2, do: String.trim(Enum.at(lines, a - 2)), else: ""
        below = String.trim(Enum.at(lines, b, ""))
        %{above: above == "" or String.ends_with?(above, " do"), below: below in ["", "end"]}
      end

    {normalise(rest), for({a, b} <- groups, do: Enum.slice(lines, (a - 1)..(b - 1))), sits}
  end

  defp normalise(lines) do
    padded = ["" | lines] ++ [""]

    padded
    |> Enum.chunk_every(3, 1, :discard)
    |> Enum.reject(fn [above, line, below] ->
      line == "" and (String.ends_with?(above, " do") or String.trim(below) == "end")
    end)
    |> Enum.map(fn [_above, line, _below] -> line end)
    |> Enum.reduce([], fn
      "", ["" | _] = acc -> acc
      line, acc -> [line | acc]
    end)
    |> Enum.reverse()
  end

  defp attributes_from(previous, line) do
    Enum.reduce_while(previous, line, fn
      {:@, _, [{attr, _, _}]} = node, line when attr in [:doc, :spec, :impl, :deprecated] ->
        case Sourceror.get_range(node) do
          %{start: [line: from, column: _], end: [line: to, column: _]} when to == line - 1 -> {:cont, from}
          _elsewhere -> {:halt, line}
        end

      _other, line ->
        {:halt, line}
    end)
  end

  defp comments_from(lines, line) do
    if line >= 2 and String.starts_with?(String.trim_leading(Enum.at(lines, line - 2)), "#"),
      do: comments_from(lines, line - 1),
      else: line
  end

  # Only a move that took nothing with it and changed nothing around it can be undone by a move
  # back: a helper made public, an alias added or a call requalified stays so. The rest is
  # :skipped, counted apart from a refusal.
  defp clean?(report) do
    keys = ~w(carried attributes directives qualified published delegated)a
    if Enum.all?(keys, &(report[&1] in [nil, [], %{}])), do: :clean, else: :skipped
  end

  # Every edit made, in parallel: each parses the whole source (clause.ex's stmt check is 573 of
  # them: 44 s at load 21, one after another). The outcome stays in this process, whose cache of
  # the source's own format is the slow part a task of its own would remake per edit.
  # `at_most:` spreads that many edits evenly over the file, starting at `seed:` mod the stride,
  # so runs with different seeds cover every edit between them.
  defp outs(source, check, opts) do
    edits = edits(source, check)
    stride = stride(length(edits), Keyword.get(opts, :at_most))

    edits
    |> Enum.drop(rem(Keyword.get(opts, :seed, 0), stride))
    |> Enum.take_every(stride)
    |> Task.async_stream(fn {label, edit} -> {label, edit.()} end, ordered: true, timeout: :infinity)
    |> Enum.map(fn {:ok, made} -> made end)
  end

  defp stride(_count, nil), do: 1
  defp stride(count, at_most), do: max(1, div(count + at_most - 1, at_most))
end
