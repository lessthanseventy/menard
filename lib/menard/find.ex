defmodule Menard.Find do
  @moduledoc """
  Search that knows what a call, a def or an alias is — grep for code. Every hit is
  `%{line, column, kind, text}` from the node's own source range; strings and comments never
  match. `calls/2` takes a bare local name or `Mod.fun`, and resolves the file's aliases so an
  aliased call (`Channels.general`) is found by its full name (`Server.Channels.general`).
  """

  alias Menard.Source
  alias Sourceror.Zipper

  @def_kinds Menard.Tree.def_kinds()

  @type hit :: %{line: pos_integer(), column: pos_integer(), kind: atom(), text: String.t()}

  @doc ~s|Call sites of `target`: `"fun"` (local) or `"Mod.Sub.fun"` (remote, alias-aware).|
  @spec calls(String.t(), String.t()) :: [hit()]
  def calls(source, target) do
    {mod, fun} = split_target(target)

    # a def head looks exactly like a local call — those positions are excluded
    heads = source |> walk(&def_head/2) |> MapSet.new(&{&1.line, &1.column})

    source
    |> walk(&call_to(&1, &2, mod, fun))
    |> Enum.reject(&MapSet.member?(heads, {&1.line, &1.column}))
    |> Kernel.++(heex_calls(source, mod, fun))
    |> Kernel.++(self_calls(source, mod, fun))
    |> Kernel.++(imported_calls(source, mod, fun))
    |> Enum.sort_by(&{&1.line, &1.column})
  end

  @doc """
  The calls to `name_arity` left in `root`'s lib/ and test/ once it is deleted from `file` (whose
  source before the delete is `source`), as `file:line: call`, one inside a test with its label: the
  file's own local calls, and every file's remote ones by the module's full name. What a
  whole-function delete answers with, so the agent fixes or deletes those on purpose.
  """
  @spec left(String.t(), String.t(), String.t(), String.t()) :: [String.t()]
  def left(root, file, source, name_arity) do
    [spec | _] = String.split(name_arity, "/")

    {mod, fun} =
      case String.split(spec, ".") do
        [fun] -> {own_module(source), fun}
        parts -> {parts |> Enum.drop(-1) |> Enum.join("."), List.last(parts)}
      end

    # Never raises: the delete this answers for is already written, and a raise lost its reply. An
    # empty lib/ holds no calls (files/1 calls it an error), and a file that cannot be read says so.
    files = for dir <- ["lib", "test"], f <- Path.wildcard(Path.join([root, dir, "**/*.{ex,exs}"])), do: f

    for f <- Enum.uniq([file | files]), line <- left_in(f, root, f == file, mod, fun), do: line
  end

  @doc "Definitions of `name` or `name/arity`, any def kind."
  @spec defs(String.t(), String.t()) :: [hit()]
  def defs(source, name_arity) do
    {name, arity} = split_name_arity(name_arity)
    walk(source, &def_of(&1, &2, name, arity))
  end

  @doc """
  Where each clause of `mod`'s `fun` names it in its head, as `{line, column}`: the position a
  language server's references take. A module nested in `mod` keeps its own.
  """
  @spec def_sites(String.t(), String.t(), String.t()) :: [{pos_integer(), pos_integer()}]
  def def_sites(source, mod, fun) do
    with {:ok, ast} <- Menard.Source.parse(source),
         modules = Menard.Tree.modules(ast),
         {^mod, node} <- List.keyfind(modules, mod, 0) do
      nested = for {name, n} <- modules, String.starts_with?(name, mod <> "."), do: lines(n)

      for %{line: l, column: c, kind: kind} <- defs(source, fun),
          l in lines(node),
          not Enum.any?(nested, &(l in &1)),
          do: {l, c + String.length(Atom.to_string(kind)) + 1}
    else
      _ -> []
    end
  end

  @doc "Where module `mod` is aliased (`alias A.B` or `alias A.{B, C}`)."
  @spec aliases(String.t(), String.t()) :: [hit()]
  def aliases(source, mod) do
    walk(source, &alias_of(&1, &2, mod))
  end

  @doc """
  The `defdelegate`s of `source` that delegate to `mod`'s `fun`: `to:` names `mod` (through the
  file's aliases) and the function is `as:`, or the delegator's own name when there is none.
  """
  @spec delegations(String.t(), String.t(), String.t()) :: [hit()]
  def delegations(source, mod, fun) do
    walk(source, &delegation(&1, &2, mod, fun))
  end

  @doc """
  The files `paths` name, for either door: a directory is its Elixir files, a glob its matches. A
  path that matches nothing is an error, not an empty answer that reads as "no references".
  """
  @spec files([String.t()]) :: {:ok, [String.t()]} | {:error, String.t()}
  def files(paths) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, acc} ->
      found = if File.dir?(path), do: own_files(path), else: Path.wildcard(path)

      if found == [], do: {:halt, {:error, "#{path} matches no file"}}, else: {:cont, {:ok, acc ++ found}}
    end)
  end

  # -- walking ---------------------------------------------------------------

  # Walk every node with the aliases seen so far (a flat, file-wide map — good enough for a
  # module's worth of `alias` lines); `match.(node, aliases)` answers `{kind, node_to_report}`.
  # A directory's Elixir files, the project's own, not deps/ and _build/. What the hooks prune
  # (Menard.Hook), pruned.
  defp own_files(dir) do
    for file <- Path.wildcard(Path.join(dir, "**/*.{ex,exs}"), match_dot: false),
        not Enum.any?(Path.split(Path.relative_to(file, dir)), &(&1 in ~w(deps _build node_modules))),
        do: file
  end

  defp walk(source, match) do
    case Menard.Source.parse(source) do
      {:ok, ast} ->
        scopes = scoped_aliases(ast)

        ast
        |> Zipper.zip()
        |> Zipper.traverse_while([], &visit(&1, &2, match, scopes))
        |> elem(1)
        |> Enum.reverse()

      {:error, _} ->
        []
    end
  end

  # a @spec, a @callback, a type: they name a function, and call and define nothing
  defp visit(zipper, hits, match, scopes) do
    if typed?(Zipper.node(zipper)) do
      {:skip, zipper, hits}
    else
      {zipper, hits} = add_hit(zipper, hits, match.(Zipper.node(zipper), aliases_at(zipper, scopes)))
      {:cont, zipper, hits}
    end
  end

  # An alias is its module's and the modules' inside it: read as one map for the file, `A` aliased
  # to one module in one `defmodule` named it in every other. A file whose modules all read alike
  # (nearly every file: one module) is one map, and no node looks for the module it is in.
  defp scoped_aliases(ast) do
    root = aliases_in(without_modules(ast), nil)
    modules = for {name, node} <- Menard.Tree.modules(ast), do: {name, node, Menard.Tree.line_span(node)}

    scopes =
      Map.new(modules, fn {_name, {:defmodule, meta, _}, {a, b}} ->
        around =
          modules
          |> Enum.filter(fn {_, _, {c, d}} -> c <= a and b <= d end)
          |> Enum.sort_by(fn {_, _, {c, d}} -> c - d end)

        {{meta[:line], meta[:column]},
         Enum.reduce(around, root, fn {name, {:defmodule, _, [_name | body]}, _}, acc ->
           Map.merge(acc, aliases_in(without_modules(body), name))
         end)}
      end)

    case Enum.uniq([root | Map.values(scopes)]) do
      [one] ->
        one

      [_ | _] when map_size(scopes) == 1 ->
        scopes |> Map.values() |> hd()

      _ ->
        {root, scopes}
    end
  end

  defp without_modules(ast) do
    Macro.prewalk(ast, fn
      {:defmodule, _, _} -> nil
      node -> node
    end)
  end

  defp aliases_at(_zipper, aliases) when is_map(aliases), do: aliases
  defp aliases_at(nil, {root, _scopes}), do: root

  defp aliases_at(zipper, {_root, scopes} = scoped) do
    with {:defmodule, meta, _} <- Zipper.node(zipper),
         {:ok, aliases} <- Map.fetch(scopes, {meta[:line], meta[:column]}) do
      aliases
    else
      _ -> aliases_at(Zipper.up(zipper), scoped)
    end
  end

  defp add_hit(z, acc, {kind, report}), do: {z, [hit(kind, report, nil) | acc]}
  defp add_hit(z, acc, {kind, report, text}), do: {z, [hit(kind, report, text) | acc]}
  defp add_hit(z, acc, nil), do: {z, acc}

  defp hit(kind, node, text) do
    text = text || one_line(node)

    case Sourceror.get_range(node) do
      %{start: [line: l, column: c]} -> %{line: l, column: c, kind: kind, text: text}
      _ -> %{line: 0, column: 0, kind: kind, text: text}
    end
  end

  defp typed?({:@, _, [{name, _, [_ | _]}]}),
    do: name in [:spec, :callback, :macrocallback, :type, :typep, :opaque]

  defp typed?(_node), do: false

  # the node's first line of code: a comment above it is rendered with it
  defp one_line(node) do
    lines = node |> Source.render() |> String.split("\n")
    Enum.find(lines, hd(lines), &(not String.starts_with?(String.trim_leading(&1), "#")))
  end

  # `def name(args)` as text, without the body — the head is what a search shows.
  defp head_only(kind, head), do: "#{kind} " <> Source.render(head)

  # `alias __MODULE__.X` means the module it is written in, so each module's aliases are read with its name.
  defp collect_aliases(ast) do
    ast
    |> Menard.Tree.modules()
    |> Enum.reduce(aliases_in(ast, nil), fn {mod, node}, acc -> Map.merge(acc, aliases_in(node, mod)) end)
  end

  defp aliases_in(ast, current) do
    ast
    |> Zipper.zip()
    |> Zipper.traverse(%{}, fn z, acc ->
      case Zipper.node(z) do
        {:alias, _, [{:__aliases__, _, parts}]} ->
          {z, Map.put(acc, to_string(List.last(parts)), Menard.Source.alias_name(parts, current))}

        # `alias A.B, as: C`: C is the short name, which Elixir allows only unnested
        {:alias, _, [{:__aliases__, _, parts}, [{{:__block__, _, [:as]}, {:__aliases__, _, as}}]]} ->
          {z, Map.put(acc, Menard.Source.alias_name(as), Menard.Source.alias_name(parts, current))}

        {:alias, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, subs}]} ->
          {z,
           Enum.reduce(subs, acc, fn {:__aliases__, _, p}, a ->
             Map.put(a, to_string(List.last(p)), Menard.Source.alias_name(base ++ p, current))
           end)}

        _ ->
          {z, acc}
      end
    end)
    |> elem(1)
  end

  # A module reference's full name: the first segment may be an alias. Names are text, the aliases'
  # and the target's alike: an atom per target asked for is never collected by the VM
  defp expand([first | rest], aliases) do
    case Map.fetch(aliases, Menard.Source.alias_name([first])) do
      {:ok, full} -> Enum.join([full | Enum.map(rest, &to_string/1)], ".")
      :error -> Menard.Source.alias_name([first | rest])
    end
  end

  defp split_target(target) do
    case String.split(target, ".") do
      [fun] -> {nil, fun}
      parts -> {parts |> Enum.drop(-1) |> Enum.join("."), List.last(parts)}
    end
  end

  defp split_name_arity(spec) do
    case String.split(spec, "/") do
      [name, arity] -> {name, String.to_integer(arity)}
      [name] -> {name, nil}
    end
  end

  # `__MODULE__.fun()` names the module it is written in, which the file-wide alias map cannot say:
  # each module's own calls, a nested module's left to it
  # a bare call in a module that imports the target's module: `edit(…)` under `import Menard.Verbs`
  # is a call of Menard.Verbs.edit
  defp imported_calls(_source, nil, _fun), do: []

  defp imported_calls(source, mod, fun) do
    case importing(source, mod, fun) do
      [] -> []
      ranges -> for hit <- calls(source, fun), Enum.any?(ranges, &(hit.line in &1)), do: hit
    end
  end

  # the lines of each module in `source` that imports `fun` from `mod`
  defp importing(source, mod, fun) do
    case Menard.Source.parse(source) do
      {:ok, ast} ->
        aliases = collect_aliases(ast)

        for {_name, module} <- Menard.Tree.modules(ast),
            imports?(module, aliases, mod, fun),
            do: lines(module)

      {:error, _} ->
        []
    end
  end

  defp imports?(module, aliases, mod, fun) do
    Enum.any?(own_nodes(module), fn
      {:import, _, [{:__aliases__, _, parts} | opts]} ->
        named?(expand(parts, aliases), mod) and imported?(opts, fun)

      _ ->
        false
    end)
  end

  # bare, or `only:` naming it (or every function), or `except:` not naming it
  defp imported?([], _fun), do: true

  defp imported?([opts], fun) do
    text = Source.render(opts)
    named = Regex.match?(~r/\b#{Regex.escape(fun)}:/, text)

    cond do
      text =~ ~r/\bonly:\s*:(functions|macros|sigils)\b/ -> true
      text =~ ~r/\bonly:/ -> named
      text =~ ~r/\bexcept:/ -> not named
      true -> true
    end
  end

  defp self_calls(_source, nil, _fun), do: []

  defp self_calls(source, mod, fun) do
    case Menard.Source.parse(source) do
      {:ok, ast} ->
        for {name, module} <- Menard.Tree.modules(ast),
            {{:., _, [receiver, called]}, _, args} = node <- own_nodes(module),
            is_atom(called) and is_list(args) and Atom.to_string(called) == fun,
            self_ref(receiver, name) == mod do
          %{start: [line: l, column: c]} = Menard.Source.range(node, source)
          %{line: l, column: c, kind: :call, text: one_line(node)}
        end

      {:error, _} ->
        []
    end
  end

  defp own_nodes({:defmodule, _meta, [_name | body]}) do
    body
    |> Macro.prewalk([], fn
      {:defmodule, _, _}, acc -> {nil, acc}
      node, acc -> {node, [node | acc]}
    end)
    |> elem(1)
  end

  defp self_ref({:__MODULE__, _, _}, name), do: name

  defp self_ref({:__aliases__, _, [{:__MODULE__, _, _} | _] = parts}, name),
    do: Menard.Source.alias_name(parts, name)

  defp self_ref(_receiver, _name), do: nil

  # a local capture is a call: `&line_total/1`, or `clause delete`'s `left` answers [] over a module
  # that then does not build. A remote one's callee, `Price.of()`, is a remote call already.
  defp call_to({:&, _, [{:/, _, [{name, _, ctx}, _arity]}]} = node, _aliases, nil, fun)
       when is_atom(name) and is_atom(ctx),
       do: if(Atom.to_string(name) == fun, do: {:call, node})

  defp call_to({name, _meta, args} = node, _aliases, nil, fun) when is_atom(name) and is_list(args),
    do: if(Atom.to_string(name) == fun, do: {:call, node})

  defp call_to({{:., _, [{:__aliases__, _, parts}, name]}, _meta, args} = node, aliases, mod, fun)
       when is_atom(name) and is_list(args) and not is_nil(mod) do
    if Atom.to_string(name) == fun and named?(expand(parts, aliases), mod), do: {:call, node}, else: nil
  end

  defp call_to(_node, _aliases, _mod, _fun), do: nil

  # a file without the function's name in it holds no call to it, and is not parsed: as `find`
  # does, so a move with no `root:` does not parse every file of menard's own for a name none has
  defp left_in(f, root, own?, mod, fun) do
    case File.read(f) do
      {:ok, text} ->
        if String.contains?(text, fun),
          do: text |> left_hits(own?, mod, fun) |> Enum.map(&left_line(f, root, text, &1)),
          else: []

      {:error, reason} ->
        ["#{Path.relative_to(f, root)}: not read (#{:file.format_error(reason)})"]
    end
  end

  # every file's remote calls by the module's full name, and the file's own local ones
  defp left_hits(text, own?, mod, fun) do
    remote = if mod, do: calls(text, "#{mod}.#{fun}"), else: []
    local = if own?, do: calls(text, fun), else: []
    remote ++ local
  end

  defp left_line(f, root, text, hit) do
    test =
      text
      |> Menard.Block.list()
      |> List.wrap()
      |> Enum.filter(&match?({:test, _label, line} when line <= hit.line, &1))
      |> List.last()

    where = Path.relative_to(f, root) <> ":#{hit.line}"
    if test, do: ~s(#{where}, in test "#{elem(test, 1)}": #{hit.text}), else: "#{where}: #{hit.text}"
  end

  defp own_module(source) do
    with {:ok, ast} <- Menard.Source.parse(source),
         [{name, _node} | _] <- Menard.Tree.modules(ast),
         do: name,
         else: (_ -> nil)
  end

  # ~H is a string to the AST, so a call in its `{…}` or `<%= … %>` was never found: explore-callers
  # answered two callers of four. Those are Elixir, matched as written (`Alias.fun(` or `fun(`);
  # the markup around them is not.
  defp heex_calls(source, mod, fun) do
    case Menard.Source.parse(source) do
      {:ok, ast} ->
        aliases = collect_aliases(ast)
        name = Regex.escape(to_string(fun))

        call =
          if mod,
            do: ~r/(?<![\w.@:])((?:[A-Z]\w*\.)+)#{name}\(/,
            else: ~r/(?<![\w.@:?!])()#{name}\(/

        for {:sigil_H, _meta, _args} = node <- ast |> Macro.prewalker() |> Enum.to_list(),
            {line, column, code} <- Menard.Source.heex_expressions(source, node),
            [{at, _}, {m, ml}] <- Regex.scan(call, code, return: :index),
            is_nil(mod) or named?(expand(module_parts(binary_part(code, m, ml)), aliases), mod) do
          {line, column} = Menard.Source.advance({line, column}, binary_part(code, 0, at))
          rest = binary_part(code, at, byte_size(code) - at)

          %{
            line: line,
            column: column,
            kind: :call,
            text: rest |> String.split("\n") |> hd() |> String.trim()
          }
        end

      _ ->
        []
    end
  end

  defp delegation({:defdelegate, _, [{name, _, _}, opts]} = node, aliases, mod, fun)
       when is_atom(name) and is_list(opts) do
    keys = for {{:__block__, _, [key]}, value} <- opts, into: %{}, do: {key, value}

    with %{to: {:__aliases__, _, parts}} <- keys,
         true <- named?(expand(parts, aliases), mod),
         true <- delegated(name, keys) == fun do
      {:delegate, node}
    else
      _ -> nil
    end
  end

  defp delegation(_node, _aliases, _mod, _fun), do: nil

  defp delegated(_name, %{as: {:__block__, _, [as]}}) when is_atom(as), do: Atom.to_string(as)
  defp delegated(name, _keys), do: Atom.to_string(name)

  # `mod` as a caller wrote it: the full name, or its last segments (`Channels` of Server.Channels)
  defp named?(full, mod), do: full == mod or String.ends_with?(full, "." <> mod)

  defp module_parts(prefix),
    do: prefix |> String.trim_trailing(".") |> String.split(".")

  defp def_head({kind, _meta, [head | _]}, _aliases) when kind in @def_kinds, do: {:head, strip_guard(head)}
  defp def_head(_node, _aliases), do: nil

  defp strip_guard({:when, _, [call | _]}), do: call
  defp strip_guard(call), do: call

  defp def_of({kind, _meta, [head | _]} = node, _aliases, name, arity) when kind in @def_kinds do
    case Menard.Tree.name_arity(head) do
      {n, a} when is_atom(n) and (is_nil(arity) or a == arity) ->
        if Atom.to_string(n) == name, do: {kind, node, head_only(kind, head)}

      _ ->
        nil
    end
  end

  defp def_of(_node, _aliases, _name, _arity), do: nil

  defp lines(node) do
    %{start: [line: first, column: _], end: [line: last, column: _]} = Sourceror.get_range(node)
    first..last
  end

  defp alias_of({:alias, _meta, [{:__aliases__, _, parts} | _as]} = node, _aliases, mod) do
    if Menard.Source.alias_name(parts) == mod, do: {:alias, node}, else: nil
  end

  defp alias_of({:alias, _meta, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, subs}]} = node, _aliases, mod) do
    if Enum.any?(subs, fn {:__aliases__, _, p} -> Menard.Source.alias_name(base ++ p) == mod end),
      do: {:alias, node},
      else: nil
  end

  defp alias_of(_node, _aliases, _mod), do: nil
end
