defmodule Menard.Git.MergeByFunction do
  @moduledoc """
  A three-way merge of an Elixir file by its units, not its lines: each def with its clauses and
  the `@doc`/`@spec`/`@impl` above them, each other top-level form, and each `defmodule`,
  `defimpl`, `defprotocol` and `describe`, whose own units merge in turn when both sides changed
  it. A unit one side changed, added or removed is taken from that side; one both changed
  differently is a conflict.

  The result is ours' text with theirs' units edited in, so ours' layout stays as it was: a unit
  theirs changed replaces ours' lines, one theirs removed is cut with a blank line, and one theirs
  added goes after its nearest neighbour that is still there, behind ours' own new units at that
  place.

  A form other than a def is keyed by its head (`@moduledoc`, `use Foo`, `test "x"`), so two
  different edits of one form are a conflict, not two copies; a head written more than once
  (`@behaviour`) is keyed by its whole text.
  """

  @attached [:doc, :impl, :spec, :deprecated, :dialyzer, :decorate]
  @containers [:defmodule, :defimpl, :defprotocol, :describe]

  @type taken :: %{text: String.t(), ours: [String.t()], theirs: [String.t()]}

  @doc """
  Merges `ours` and `theirs`, each changed from `base`. `{:ok, %{text, ours, theirs}}` names the
  units each side's change brought in; `{:error, {:both_changed, names}}` names the units both
  changed differently (or one removed and the other changed); `:unparsed` when a side does not
  parse, a def's clauses are split apart, or theirs changed text outside every unit (a trailing
  comment, a `defmodule` line), which a merge by unit would drop.
  """
  @spec merge(String.t(), String.t(), String.t()) ::
          {:ok, taken()} | {:error, {:both_changed, [String.t()]}} | :unparsed
  def merge(base, ours, theirs) do
    with {:ok, b} <- read(base),
         {:ok, o} <- read(ours),
         {:ok, t} <- read(theirs) do
      acc = %{
        edits: [],
        ours: [],
        theirs: [],
        conflicts: [],
        unparsed: false,
        olines: o.lines,
        tlines: t.lines
      }

      acc = merge_container(b.root, o.root, t.root, acc)

      cond do
        acc.unparsed ->
          :unparsed

        acc.conflicts != [] ->
          {:error, {:both_changed, Enum.reverse(acc.conflicts)}}

        true ->
          {:ok,
           %{
             text: apply_edits(o.lines, acc.edits),
             ours: Enum.reverse(acc.ours),
             theirs: Enum.reverse(acc.theirs)
           }}
      end
    end
  end

  defp read(source) do
    case Sourceror.parse_string(source) do
      {:ok, ast} ->
        lines = String.split(source, "\n")
        {:ok, %{lines: lines, root: build(forms(ast), lines, nil, {0, length(lines) - 1}, 0)}}

      {:error, _} ->
        :unparsed
    end
  end

  defp forms({:__block__, _meta, forms}) when is_list(forms), do: forms
  defp forms(form), do: [form]

  # A container: its units in order, the trimmed lines of its range no unit covers, and the line a
  # unit goes on when it is the first.
  defp build(forms, lines, mod, {a, b}, top) do
    units = units(forms, lines, mod)
    covered = MapSet.new(Enum.flat_map(units, fn %{range: {x, y}} -> x..y//1 end))

    skel =
      for i <- a..b//1,
          not MapSet.member?(covered, i),
          (line = String.trim(Enum.at(lines, i, ""))) != "",
          do: line

    %{units: units, skel: skel, top: top}
  end

  defp units(forms, lines, mod) do
    {units, pending} =
      Enum.reduce(forms, {[], []}, fn form, {units, pending} ->
        cond do
          attached?(form) ->
            {units, pending ++ [form]}

          def_key(form) != nil ->
            {def_unit(units, pending, form, lines, mod), []}

          true ->
            {[unit(form, lines, mod) | Enum.reverse(Enum.map(pending, &unit(&1, lines, mod)), units)], []}
        end
      end)

    Enum.reverse(Enum.reverse(Enum.map(pending, &unit(&1, lines, mod)), units))
  end

  defp def_unit(units, pending, form, lines, mod) do
    {name, arity} = def_key(form)
    key = if mod, do: "#{mod}.#{name}/#{arity}", else: "#{name}/#{arity}"
    {a, b} = range(pending ++ [form])

    case units do
      [%{key: ^key, kind: :def, range: {pa, _}} = last | rest] ->
        [unit_text(%{last | range: {pa, b}}, lines) | rest]

      _ ->
        [unit_text(%{key: key, name: key, kind: :def, range: {a, b}}, lines) | units]
    end
  end

  defp unit(form, lines, mod) do
    {a, b} = range([form])

    case container(form, lines, mod) do
      {key, name, children} ->
        unit_text(%{key: key, name: name, kind: :container, range: {a, b}, children: children}, lines)

      nil ->
        unit_text(%{key: form_key(form), name: named(mod, form_key(form)), kind: :form, range: {a, b}}, lines)
    end
  end

  defp container({kind, _meta, [first | _] = args} = node, lines, mod) when kind in @containers do
    with [{{:__block__, do_meta, [:do]}, body}] <- List.last(args),
         {a, b} when b > a <- range([node]) do
      head = "#{kind} #{Sourceror.to_string(first)}"
      inner = if kind == :defmodule, do: named_module(mod, first), else: mod
      name = if kind == :defmodule, do: inner, else: named(mod, head)
      {head, name, build(forms(body), lines, inner, {a, b}, do_meta[:line])}
    else
      _ -> nil
    end
  end

  defp container(_node, _lines, _mod), do: nil

  defp named_module(nil, alias), do: Sourceror.to_string(alias)
  defp named_module(mod, alias), do: mod <> "." <> Sourceror.to_string(alias)

  defp named(nil, key), do: key
  defp named(mod, key), do: "#{mod}: #{key}"

  defp unit_text(%{range: {a, b}} = unit, lines) do
    Map.put(unit, :text, lines |> Enum.slice(a..b//1) |> dedent() |> Enum.join("\n"))
  end

  # a heredoc's inner indentation is content, so only the unit's common indent is dropped
  defp dedent(unit_lines) do
    indent =
      unit_lines
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.map(&(String.length(&1) - String.length(String.trim_leading(&1))))
      |> Enum.min(fn -> 0 end)

    Enum.map(unit_lines, &String.slice(&1, indent..-1//1))
  end

  defp range(forms) do
    ranges = Enum.map(forms, &Sourceror.get_range(&1, include_comments: true))
    {hd(ranges).start[:line] - 1, List.last(ranges).end[:line] - 1}
  end

  defp attached?({:@, _meta, [{name, _, _}]}), do: name in @attached
  defp attached?(_form), do: false

  defp def_key({kind, _meta, [head | _]}) do
    if kind in Menard.Tree.def_kinds(), do: head_key(head)
  end

  defp def_key(_form), do: nil

  defp head_key({:when, _meta, [head | _]}), do: head_key(head)
  defp head_key({name, _meta, args}) when is_atom(name) and is_list(args), do: {name, length(args)}
  defp head_key({name, _meta, ctx}) when is_atom(name) and is_atom(ctx), do: {name, 0}
  defp head_key(_head), do: nil

  defp form_key({:@, _meta, [{name, _, _}]}), do: "@#{name}"
  defp form_key({name, _meta, [first | _]}) when is_atom(name), do: "#{name} #{Sourceror.to_string(first)}"
  defp form_key(form), do: Sourceror.to_string(form)

  # base is nil for a container both sides added
  defp merge_container(b, o, t, acc) do
    b = b || %{units: [], skel: o.skel}

    if t.skel != b.skel and t.skel != o.skel do
      %{acc | unparsed: true}
    else
      merge_units(b.units, o.units, t.units, o, acc)
    end
  end

  defp merge_units(b_units, o_units, t_units, o, acc) do
    multi = multi([b_units, o_units, t_units])
    [b_units, o_units, t_units] = Enum.map([b_units, o_units, t_units], &rekey(&1, multi))

    if Enum.any?([b_units, o_units, t_units], &duplicate_keys?/1) do
      %{acc | unparsed: true}
    else
      bm = Map.new(b_units, &{&1.key, &1})
      om = Map.new(o_units, &{&1.key, &1})
      tm = Map.new(t_units, &{&1.key, &1})

      keys = Enum.uniq(Enum.map(o_units ++ t_units ++ b_units, & &1.key))
      {acc, removed} = Enum.reduce(keys, {acc, []}, &unit_merge(&1, bm, om, tm, &2))

      acc
      |> removals(removed)
      |> inserts(o_units, t_units, bm, om, removed, o.top)
    end
  end

  # A container both sides still have is merged unit by unit even when one side left it alone, so
  # the reply names the functions taken, not the module.
  defp unit_merge(key, bm, om, tm, {acc, removed}) do
    case {bm[key], om[key], tm[key]} do
      {b, %{kind: :container} = o, %{kind: :container} = t} when b == nil or b.kind == :container ->
        {merge_container(b && b.children, o.children, t.children, acc), removed}

      {b, o, t} ->
        leaf_merge(b, o, t, {acc, removed})
    end
  end

  defp leaf_merge(b, o, t, {acc, removed}) do
    cond do
      same?(o, b) and same?(t, b) -> {acc, removed}
      same?(o, t) or same?(t, b) -> {took(acc, :ours, o || b), removed}
      same?(o, b) -> theirs(o, t, {acc, removed})
      true -> {%{acc | conflicts: [(o || t).name | acc.conflicts]}, removed}
    end
  end

  # theirs' new units are placed by inserts/7, which knows their neighbours
  defp theirs(nil, t, {acc, removed}), do: {took(acc, :theirs, t), removed}
  defp theirs(o, nil, {acc, removed}), do: {took(acc, :theirs, o), [o.range | removed]}
  defp theirs(o, t, {acc, removed}), do: {acc |> took(:theirs, t) |> replace(o.range, t.range), removed}

  defp same?(nil, nil), do: true
  defp same?(%{text: text}, %{text: text}), do: true
  defp same?(_a, _b), do: false

  defp took(acc, side, unit), do: Map.update!(acc, side, &[unit.name | &1])

  defp replace(acc, {a, b}, {ta, tb}) do
    %{acc | edits: [{a, b - a + 1, Enum.slice(acc.tlines, ta..tb//1)} | acc.edits]}
  end

  defp multi(sides) do
    sides
    |> Enum.flat_map(fn units ->
      units
      |> Enum.filter(&(&1.kind == :form))
      |> Enum.frequencies_by(& &1.key)
      |> Enum.filter(fn {_k, n} -> n > 1 end)
    end)
    |> MapSet.new(fn {k, _n} -> k end)
  end

  defp rekey(units, multi) do
    Enum.map(units, fn u ->
      if u.kind == :form and MapSet.member?(multi, u.key), do: %{u | key: "text:" <> u.text}, else: u
    end)
  end

  defp duplicate_keys?(units), do: length(Enum.uniq_by(units, & &1.key)) != length(units)

  # Removed ranges next to each other (only blank lines between) are cut as one, so the blank
  # line each would take is not taken twice.
  defp removals(acc, removed) do
    removed
    |> Enum.sort()
    |> Enum.reduce([], fn
      {a, b}, [{pa, pb} | rest] ->
        if blank_between?(acc.olines, pb, a), do: [{pa, b} | rest], else: [{a, b}, {pa, pb} | rest]

      span, [] ->
        [span]
    end)
    |> Enum.reduce(acc, fn span, acc ->
      {a, b} = with_blank(acc.olines, span)
      %{acc | edits: [{a, b - a + 1, []} | acc.edits]}
    end)
  end

  defp blank_between?(lines, pb, a), do: Enum.all?((pb + 1)..(a - 1)//1, &blank?(lines, &1))

  defp blank?(lines, i), do: i >= 0 and String.trim(Enum.at(lines, i, "x")) == ""

  defp with_blank(lines, {a, b}) do
    cond do
      blank?(lines, b + 1) -> {a, b + 1}
      blank?(lines, a - 1) -> {a - 1, b}
      true -> {a, b}
    end
  end

  # Theirs' new units, each run of them after the nearest unit before it that the result keeps,
  # and behind ours' own new units there.
  defp inserts(acc, o_units, t_units, bm, om, removed, top) do
    kept = Enum.reject(o_units, &(&1.range in removed))
    kept_keys = MapSet.new(kept, & &1.key)

    {groups, _anchor} =
      Enum.reduce(t_units, {[], :top}, fn u, {groups, anchor} ->
        cond do
          MapSet.member?(kept_keys, u.key) -> {groups, u.key}
          Map.has_key?(om, u.key) or Map.has_key?(bm, u.key) -> {groups, anchor}
          true -> {[{anchor, u} | groups], anchor}
        end
      end)

    groups
    |> Enum.reverse()
    |> Enum.group_by(fn {anchor, _u} -> anchor end, fn {_anchor, u} -> u end)
    |> Enum.reduce(acc, fn {anchor, units}, acc ->
      text =
        units
        |> Enum.map(&Enum.slice(acc.tlines, elem(&1.range, 0)..elem(&1.range, 1)//1))
        |> Enum.intersperse([""])
        |> Enum.concat()

      %{acc | edits: [insert_at(kept, bm, anchor, text, top) | acc.edits]}
    end)
  end

  defp insert_at(kept, bm, anchor, text, top) do
    after_anchor =
      case anchor do
        :top -> kept
        key -> kept |> Enum.drop_while(&(&1.key != key)) |> tl()
      end

    ours_new = Enum.take_while(after_anchor, &(not Map.has_key?(bm, &1.key)))
    before = List.last(ours_new) || Enum.find(kept, &(&1.key == anchor))

    cond do
      before != nil -> {elem(before.range, 1) + 1, 0, ["" | text]}
      kept == [] -> {top, 0, text}
      true -> {top, 0, text ++ [""]}
    end
  end

  defp apply_edits(lines, edits) do
    edits
    |> Enum.sort_by(fn {pos, drop, _} -> {pos, drop > 0} end, :desc)
    |> Enum.reduce(lines, fn {pos, drop, new}, acc ->
      {head, rest} = Enum.split(acc, pos)
      head ++ new ++ Enum.drop(rest, drop)
    end)
    |> Enum.join("\n")
  end
end
