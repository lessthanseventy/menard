defmodule Menard.Move do
  @moduledoc """
  `clause move`: functions out of one module and into another, as many as a call names — the tool
  for splitting a module, one call per new module. What the moved code needs goes with it rather
  than being left broken:

  - a private helper only the moved functions call travels with them; one that a function staying
    behind also calls stays, made public, and the moved code calls it there (`published`); one the
    caller named in the move goes, public where it lands, and what stays calls it there;
  - the module attributes it reads are copied, and leave the source when nothing there reads them;
  - the `alias`, `import` and `require` lines it uses are added to the destination, and only those:
    an unused one fails a `--warnings-as-errors` build, so the source loses the ones it stops using;
  - a call back to a public function that stays, and `__MODULE__`, now name the source module;
  - with `delegate`, each public function moved leaves a `defdelegate` where it was, its defaults
    kept, so every caller keeps working. Without, the reply names the calls left pointing at nothing.

  Both files are parse-checked before either is written — a move that half lands is worse than one
  that does not. A missing destination is created, named after its path the way a generator would
  (`as:` overrides).
  """

  import Menard.Source, only: [parse: 1]
  alias Menard.Attr
  alias Menard.Clause
  alias Menard.Deps
  alias Menard.Directive
  alias Menard.Source
  alias Menard.Tree

  @private [:defp, :defmacrop, :defguardp]
  @macros [:defmacro, :defguard]
  @typespecs [:spec, :type, :typep, :opaque, :callback, :macrocallback]
  @directives [:import, :require, :alias]
  # what a local call resolves to with nothing defined or imported
  @builtin for m <- [Kernel, Kernel.SpecialForms],
               kind <- [:functions, :macros],
               {name, _arity} <- m.__info__(kind),
               into: MapSet.new([:when]),
               do: name

  @tests [:test, :describe]

  @setups [:setup, :setup_all]
  @moving " (menard: moving)"

  # what moved by its label, the helpers that came along; no delegate stands in for a test
  @exunit for m <- [ExUnit.Assertions, ExUnit.Callbacks, ExUnit.Case],
              Code.ensure_loaded?(m),
              kind <- [:functions, :macros],
              {name, _} <- m.__info__(kind),
              into: MapSet.new(),
              do: Atom.to_string(name)

  @doc """
  Move `names` (`"name/arity"`: a list, or comma-separated) from `file` to `dest`, absolute paths.
  `module:` picks the destination module in a file with several, `as:` names a created one and
  `moduledoc:` gives it its `@moduledoc`; `delegate: true` leaves a `defdelegate` for each public
  function moved; `public: true` makes each moved function public in its new module (helpers into
  test/support), listed under `published` with the helpers that stayed and were made public;
  `root:` is where the calls left behind are looked for, without `delegate`; `version:` is the
  source's version the caller read, refused when it has changed (unless `force: true`), again under
  the write's lock; `format_as:` maps a path to the one whose project formats it, for a move made
  on copies (`Menard.Scratch`).

  Returns `{:ok, reply}`: `created` (the new module's name, else nil), `moved`, `carried` (the
  private helpers that came along), `attributes` and `directives` (what the destination gained),
  `unresolved` (each call only a `use` or an import without `only:` may answer, with those: not
  copied, as the AST cannot say which), `qualified` (the calls back to the source, and its types,
  that now name it), `delegated`, `published` (what was made public), `undocumented` (the
  destination module as `"Mod (moduledoc)"` where it has no `@moduledoc`, then those of
  `published` still lacking a `@doc` or `@spec`), `left` (each call
  still naming a moved function, without `delegate`: five per file, then how many more), `cycle`
  (what the moved code calls back where the two modules now call each other, else nil), and
  `changed`, the destination then the source, each with its version and stages. `carried`,
  `published`, `left` and `cycle` are there on every move, empty or not.
  """
  @spec run(String.t(), String.t(), String.t() | [String.t()], keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def run(file, dest, names, opts \\ []) do
    names = names(names)
    listed = Enum.join(names, ", ")
    format_as = opts[:format_as] || (& &1)

    with :ok <- apart(file, dest),
         :ok <- source_fresh(file, opts),
         {:ok, dest_source, created} <- dest_source(file, dest, opts[:as], opts[:moduledoc]),
         {:ok, plan} <- plan(File.read!(file), dest_source, names, opts),
         dest_out = with_moduledoc(plan.dest, opts[:moduledoc]),
         {:ok, dest_out} <- published(dest_out, plan.report.moved, opts[:public]),
         {:ok, _} <- Menard.Write.checked(dest, dest_out),
         {:ok, _} <- Menard.Write.checked(file, plan.source),
         :ok <- File.mkdir_p!(Path.dirname(dest)),
         {:ok, to} <-
           Menard.write(dest, dest_out,
             did: "move #{listed} into #{Path.basename(dest)}",
             format_as: format_as.(dest)
           ),
         {:ok, from} <-
           Menard.write(file, plan.source,
             did: "move #{listed} out of #{Path.basename(file)}",
             version: opts[:version],
             force: opts[:force] == true,
             format_as: format_as.(file)
           ) do
      left =
        if opts[:delegate], do: [], else: left(opts[:root] || Menard.caller_dir(), file, plan.report.moved)

      published =
        if opts[:public], do: plan.report.published ++ plan.report.moved, else: plan.report.published

      reply = %{
        created: created,
        left: left,
        published: published,
        undocumented:
          without_moduledoc(dest, dest_out, opts[:module]) ++ undocumented(published, [dest_out, plan.source]),
        cycle: cycle(plan.report, left, file, dest),
        changed: [entry(to), entry(from)],
        note: to.note
      }

      {:ok, Map.merge(plan.report, reply)}
    end
  end

  @doc """
  `block move`: tests out of one test module into another, as `run/4` moves functions. `labels`
  name the module's own `test`s and `describe`s, or with `in: DESCRIBE` tests of that describe, which
  land in a describe of its label with its setups. What they need goes with them: the private helpers only they call, the attributes they read and the alias, import and
  require lines they use; each one's `@tag` lines and the comment above it. A destination the move
  creates gets the source's `use` lines and its `setup` blocks, copied: the tests ran under them.

  A private helper a test that stays calls too is refused, naming it. A function's move makes such
  a helper public where it is; a test that called into another test module would fail whenever its
  own file ran alone, which does not load that one. Such a helper belongs in `test/support`.
  """
  @spec blocks(String.t(), String.t(), [String.t()], keyword()) :: {:ok, map()} | {:error, String.t()}
  def blocks(file, dest, labels, opts \\ []) do
    listed = Enum.map_join(labels, ", ", &inspect/1)

    with :ok <- apart(file, dest),
         {:ok, dest_source, created} <- dest_source(file, dest, opts[:as], nil),
         {:ok, source, labels, restore} <- out_of_describe(File.read!(file), dest_source, labels, opts[:in]),
         {:ok, plan} <- plan_blocks(source, dest_source, labels, created != nil),
         plan = restore.(plan),
         {:ok, _} <- Menard.Write.checked(dest, plan.dest),
         {:ok, _} <- Menard.Write.checked(file, plan.source),
         :ok <- File.mkdir_p!(Path.dirname(dest)),
         {:ok, to} <- Menard.write(dest, plan.dest, did: "move #{listed} into #{Path.basename(dest)}"),
         {:ok, from} <- Menard.write(file, plan.source, did: "move #{listed} out of #{Path.basename(file)}") do
      {:ok,
       Map.merge(plan.report, %{
         created: created,
         published: [],
         left: [],
         cycle: nil,
         changed: [entry(to), entry(from)],
         note: to.note
       })}
    end
  end

  @doc "`\"a/1,b/2\"` or a list of those: the names a move takes, trimmed, each once."
  @spec names(String.t() | [String.t()]) :: [String.t()]
  def names(names) when is_list(names), do: names |> Enum.flat_map(&names/1) |> Enum.uniq()

  def names(names) when is_binary(names),
    do: names |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()

  @doc """
  The move on sources, nothing written: `{:ok, %{source, dest, report}}`, `report` being `run/4`'s
  reply without what only the files give (`created`, `left`, `cycle`, `changed`).
  """
  @spec plan(String.t(), String.t(), [String.t()], keyword()) :: {:ok, map()} | {:error, String.t()}
  def plan(source, dest_source, names, opts \\ []) do
    case plan_once(source, dest_source, names, opts) do
      # a helper the move takes that what stays calls too: made public where it is, and the move made
      # again, the moved code now calling it there
      {:publish, keys, mod} ->
        with {:ok, source} <- publish(source, mod, keys),
             {:ok, plan} <- plan(source, dest_source, names, opts) do
          {:ok, update_in(plan.report.published, &(Enum.map(keys, fn key -> na(key) end) ++ &1))}
        end

      planned ->
        planned
    end
  end

  @doc """
  `module split`: each top-level module of `file` into the file its name names, as written, with the
  comment above it. The module `file` itself is named for stays; a file left with no module is
  removed. Refused, nothing written, where a destination exists or two modules name one file.
  """
  @spec split_modules(String.t()) :: {:ok, map()} | {:error, String.t()}
  def split_modules(file) do
    source = File.read!(file)

    with {:ok, ast} <- parse(source),
         {:ok, root} <- root_of(file),
         lines = String.split(source, "\n"),
         going =
           for(
             {name, node} <- top_modules(ast),
             dest = module_file(root, file, name),
             dest != file,
             do: {name, dest, block_lines(node, lines)}
           ),
         :ok <- some(going, file),
         :ok <- free(going) do
      for {_name, dest, span} <- going do
        File.mkdir_p!(Path.dirname(dest))

        :ok =
          Menard.write_file(
            dest,
            lines |> Enum.slice((span.first - 1)..(span.last - 1)//1) |> Enum.join("\n") |> Kernel.<>("\n")
          )
      end

      gone = for {_, _, span} <- going, line <- span, into: MapSet.new(), do: line
      left = for {line, at} <- Enum.with_index(lines, 1), at not in gone, do: line

      kept =
        if Enum.all?(left, &(String.trim(&1) == "")) do
          File.rm!(file)
          nil
        else
          {:ok, reply} = Menard.write(file, Enum.join(left, "\n"), did: "split #{Path.basename(file)}")
          reply
        end

      # written as they were in the file, by no stage
      made =
        for {_name, dest, _span} <- going,
            do: %{file: dest, version: Menard.remember(File.read!(dest)), stages: []}

      {:ok,
       %{
         did: "split #{Path.relative_to_cwd(file)} into #{length(going)} files",
         moved: Enum.map(going, fn {name, dest, _} -> "#{name} to #{Path.relative_to(dest, root)}" end),
         changed: made ++ if(kept, do: [entry(kept)], else: []),
         removed: if(kept, do: [], else: [Path.relative_to(file, root)])
       }}
    end
  end

  defp publish(source, mod, keys) do
    Enum.reduce_while(keys, {:ok, source}, fn key, {:ok, source} ->
      case Clause.visibility(source, "#{mod}.#{na(key)}", :public) do
        out when is_binary(out) -> {:cont, {:ok, out}}
        error -> {:halt, error}
      end
    end)
  end

  defp plan_once(source, dest_source, names, opts) do
    with {:ok, ast} <- parse(source),
         {:ok, mod, module} <- source_module(ast, names),
         graph = Deps.graph(module),
         {:ok, named} <- named(names, graph, mod),
         taking = taking(named, graph),
         {:ok, shared} <- unshared(taking, named, graph, mod),
         :ok <- delegable(named, graph, opts[:delegate]),
         {:ok, dest_ast} <- parse(dest_source),
         {:ok, dest_module} <- Tree.module_scope(dest_ast, opts[:module]),
         :ok <- not_in(dest_module, taking),
         {:ok, spans} <- spans(source, mod, taking) do
      lines = String.split(source, "\n")
      # at the source's indent, as the insert takes it: a dedent pulled a heredoc's text left too,
      # and the insert (rightly) leaves a string's lines where they are
      code = Enum.map_join(taking, "\n\n", &function_text(lines, spans[&1]))

      src = %{
        source: source,
        mod: mod,
        module: module,
        graph: graph,
        named: named,
        taking: taking,
        spans: spans,
        shared: shared,
        uses_copied: false
      }

      move(src, %{code: code, dest: dest_source, module: dest_module}, opts)
    end
  end

  defp move(src, dest, opts) do
    with {:ok, needs} <- needs(src, dest.code),
         needs = own(needs, src, module_name(dest.module)),
         {:ok, ref, qualified, code} <- qualify(src, needs, dest),
         {:ok, dest_out, directives} <- dest(src, dest, code, needs, ref, opts[:module]),
         shared = Enum.map(src.shared, &na/1),
         {:ok, dest_out} <-
           reduce(shared, dest_out, &Clause.visibility(&2, "#{module_name(dest.module)}.#{&1}", :public)),
         {:ok, out, delegated} <- source_after(src, dest, needs, opts[:delegate]) do
      report = %{
        moved: Enum.map(src.named, &na/1),
        carried: src.taking |> Enum.reject(&(&1 in src.named)) |> Enum.map(&na/1),
        attributes: Enum.map(needs.values, &"@#{elem(&1, 0)}"),
        directives: directives,
        unresolved:
          Enum.map(needs.answered.open, &"#{na(&1)} (one of: #{Enum.join(needs.answered.from, "; ")})"),
        qualified: qualified,
        delegated: Enum.map(delegated, &na/1),
        published: shared
      }

      {:ok, %{source: out, dest: dest_out, report: report}}
    end
  end

  # The moved code's calls of the module it moves into are its own there: they lose the module's
  # name, and an alias only they read is not copied, as it would name the module inside itself.
  defp own(needs, src, name) do
    aliased =
      for {:alias, target, args} <- directives(src.source, src.mod),
          into: %{},
          do: {short_of(target, args), target}

    own =
      Enum.filter(needs.scan.remotes, fn {[first | rest], at, dot} ->
        Enum.join([Map.get(aliased, first, first) | rest], ".") == name and at[:line] == dot[:line]
      end)

    spare =
      for {short, calls} <- Enum.frequencies_by(own, fn {[first | _], _, _} -> first end),
          needs.named[short] == calls,
          into: MapSet.new(),
          do: short

    needs |> Map.put(:own, own) |> Map.update!(:aliases, &MapSet.difference(&1, spare))
  end

  # -- what moves -----------------------------------------------------------

  # The module the names are in: the file's one, or the one a qualified name (`Mod.fun/1`) names.
  defp source_module(ast, names) do
    qualified =
      Enum.find_value(names, fn name ->
        case name |> String.split("/") |> hd() |> String.split(".") do
          [_fun] -> nil
          parts -> parts |> Enum.drop(-1) |> Enum.join(".")
        end
      end)

    case {Tree.modules(ast), qualified} do
      {[], _} ->
        {:error, "no module in this file"}

      {[{mod, node}], nil} ->
        {:ok, mod, node}

      {modules, nil} ->
        {:error, "several modules here — qualify the names: #{Enum.map_join(modules, ", ", &elem(&1, 0))}"}

      {modules, mod} ->
        case List.keyfind(modules, mod, 0) do
          {^mod, node} -> {:ok, mod, node}
          nil -> {:error, "no module #{mod} in this file"}
        end
    end
  end

  defp named(names, graph, mod) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      bare = name |> String.split(".") |> List.last()

      case Enum.find(Map.keys(graph), &(na(&1) == bare)) do
        nil ->
          {:halt,
           {:error, "no #{bare} in #{mod} — have: #{graph |> in_order() |> Enum.map_join(", ", &na/1)}"}}

        key ->
          {:cont, {:ok, acc ++ [key]}}
      end
    end)
  end

  # The named functions and every private helper they reach, in source order.
  defp taking(named, graph) do
    reached = reach(named, graph, MapSet.new(named))
    graph |> in_order() |> Enum.filter(&MapSet.member?(reached, &1))
  end

  defp reach([], _graph, seen), do: seen

  defp reach(frontier, graph, seen) do
    next =
      for key <- frontier,
          call <- graph[key].calls,
          graph[call].kind in @private,
          not MapSet.member?(seen, call),
          uniq: true,
          do: call

    reach(next, graph, MapSet.union(seen, MapSet.new(next)))
  end

  # A private function the moved code takes that a function staying behind also calls cannot go
  # without breaking that one, nor stay private without breaking the moved code. A helper the move
  # only carried stays and goes public (`plan/4`); one the caller named was asked to go: it goes
  # public in the destination, and what stays calls it there (`there/3`).
  defp unshared(taking, named, graph, mod) do
    shared =
      for key <- taking,
          graph[key].kind in @private,
          by = for({k, %{calls: calls}} <- graph, k not in taking, MapSet.member?(calls, key), do: k),
          by != [],
          do: {key, by |> Enum.sort_by(&line(graph, &1)) |> Enum.map(&na/1)}

    case Enum.split_with(shared, fn {key, _by} -> key in named end) do
      {asked, []} -> {:ok, Enum.map(asked, &elem(&1, 0))}
      {_asked, carried} -> {:publish, Enum.map(carried, &elem(&1, 0)), mod}
    end
  end

  # What stays and called a private function the move was asked to take calls it where it went
  defp there(out, %{shared: []}, _ref), do: {:ok, out, false}

  defp there(out, src, ref) do
    with {:ok, ast} <- parse(out),
         {:ok, scan} <- scan(out) do
      {_, module} = List.keyfind(Tree.modules(ast), src.mod, 0)
      {first, last} = Tree.line_span(module)

      patches =
        for {{fun, _} = call, meta} <- scan.calls,
            meta[:line] in first..last,
            Deps.reached(src.graph, call) in src.shared,
            do: name_patch(meta, fun, "#{ref.name}.#{fun}")

      {:ok, Menard.Source.patch(out, patches), patches != []}
    end
  end

  defp delegable(named, graph, true) do
    case Enum.filter(named, &(graph[&1].kind in @macros)) do
      [] ->
        :ok

      macros ->
        {:error,
         "#{Enum.map_join(macros, ", ", &na/1)} is a macro, which no defdelegate stands in for — move it without delegate, or leave it"}
    end
  end

  defp delegable(_named, _graph, _delegate), do: :ok

  defp not_in(dest_module, taking) do
    there =
      dest_module |> Tree.definitions() |> Enum.map(fn {_kind, _, [head | _]} -> Tree.name_arity(head) end)

    case Enum.filter(taking, &(&1 in there)) do
      [] -> :ok
      clash -> {:error, "the destination already defines #{Enum.map_join(clash, ", ", &na/1)}"}
    end
  end

  defp spans(source, mod, taking) do
    Enum.reduce_while(taking, {:ok, %{}}, fn key, {:ok, acc} ->
      case Clause.spans(source, "#{mod}.#{na(key)}") do
        {:ok, spans} -> with_gaps_empty(source, key, spans, acc)
        error -> {:halt, error}
      end
    end)
  end

  # A statement between a function's clauses (`defoverridable`, an attribute the next clause reads)
  # would stay behind as the clauses leave, and the clauses would land as one function.
  defp with_gaps_empty(source, key, spans, acc) do
    lines = String.split(source, "\n")

    between =
      spans
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.flat_map(fn [{_, b}, {next, _}] -> Enum.slice(lines, (b + 1)..(next - 1)//1) end)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))

    case between do
      [] ->
        {:cont, {:ok, Map.put(acc, key, spans)}}

      [first | _] ->
        {:halt,
         {:error, "#{na(key)} has `#{first}` between its clauses: it would stay behind. Move it by hand."}}
    end
  end

  # A function's clauses as written, a blank line between two of them kept.
  defp function_text(lines, spans) do
    spans
    |> Enum.chunk_every(2, 1)
    |> Enum.flat_map(fn
      [{a, b}, {next, _}] ->
        gap = Enum.slice(lines, (b + 1)..(next - 1)//1)
        Enum.slice(lines, a..b) ++ if(Enum.all?(gap, &(String.trim(&1) == "")), do: gap, else: [])

      [{a, b}] ->
        Enum.slice(lines, a..b)
    end)
    |> Enum.join("\n")
  end

  # -- what the moved code needs --------------------------------------------

  # What code reads from its module: the aliases (by first segment), the attributes, each local call
  # with where it is written, and where it says `__MODULE__`. A typespec is read for its aliases and
  # `__MODULE__` only: `list(t())` there is a type, not a call to `list/1`.
  defp scan(code) do
    empty = %{
      aliases: MapSet.new(),
      named: %{},
      remotes: [],
      attributes: MapSet.new(),
      calls: [],
      modules: [],
      types: []
    }

    case Menard.Source.quoted(code) do
      {:ok, ast} ->
        {:ok, ast |> Macro.prewalk(&Deps.as_call/1) |> Macro.prewalk(empty, &scan_node/2) |> elem(1)}

      {:error, reason} ->
        {:error, "the moved code does not parse — #{inspect(reason)}"}
    end
  end

  defp scan_node({:@, _, [{kind, _, [_ | _] = args}]}, acc) when kind in @typespecs do
    {_, inner} = Macro.prewalk(typespec_body(kind, args), %{acc | calls: []}, &scan_node/2)
    {:typespec, %{inner | calls: acc.calls, types: inner.calls ++ acc.types}}
  end

  # an attribute SET: its value is read, its name is not a call
  defp scan_node({:@, meta, [{name, _, args}]}, acc) when is_atom(name) and is_list(args),
    do: {{:__block__, meta, args}, acc}

  defp scan_node({:@, _, [{name, _, ctx}]} = node, acc) when is_atom(name) and is_atom(ctx),
    do: {node, %{acc | attributes: MapSet.put(acc.attributes, name)}}

  defp scan_node({{:., dot, [{:__aliases__, at, [first | _] = parts}, fun]}, _, args} = node, acc)
       when is_atom(first) and is_atom(fun) and is_list(args),
       do: {node, %{acc | remotes: [{Enum.map(parts, &Atom.to_string/1), at, dot} | acc.remotes]}}

  defp scan_node({:__aliases__, _, [first | _]} = node, acc) when is_atom(first) do
    short = Atom.to_string(first)

    {node,
     %{acc | aliases: MapSet.put(acc.aliases, short), named: Map.update(acc.named, short, 1, &(&1 + 1))}}
  end

  defp scan_node({:__MODULE__, meta, ctx} = node, acc) when is_atom(ctx),
    do: {node, %{acc | modules: [meta | acc.modules]}}

  # a bitstring segment's type (`binary-size(2)`, `unit(8)`) is no call: its value is what is read
  defp scan_node({:<<>>, meta, parts}, acc), do: {{:<<>>, meta, Enum.map(parts, &segment_value/1)}, acc}

  defp scan_node({fun, meta, args} = node, acc) when is_atom(fun) and is_list(args),
    do: {node, %{acc | calls: [{{fun, length(args)}, meta} | acc.calls]}}

  defp scan_node(node, acc), do: {node, acc}

  defp segment_value({:"::", _, [value, _type]}), do: value
  defp segment_value(part), do: part

  # What a spec's types are read from: its head's arguments, its return and its guard, not the head's
  # name, which is the function's own.
  defp typespec_body(kind, [{:when, _, [spec, guard]}]) when kind in [:spec, :callback, :macrocallback],
    do: [typespec_body(kind, [spec]), guard]

  defp typespec_body(kind, [{:"::", _, [head, return]}]) when kind in [:spec, :callback, :macrocallback],
    do: [head_args(head), return]

  defp typespec_body(_kind, args), do: args

  # The calls neither the module nor Kernel answers: an import's.
  defp unresolved(calls, graph) do
    own = graph |> Map.keys() |> MapSet.new(&elem(&1, 0))

    for {{fun, _arity} = key, _meta} <- calls,
        not MapSet.member?(own, fun),
        not MapSet.member?(@builtin, fun),
        Regex.match?(~r/^[a-z][a-zA-Z0-9_]*[?!]?$/, Atom.to_string(fun)),
        uniq: true,
        do: key
  end

  defp needs(src, code) do
    with {:ok, scan} <- scan(code),
         {:ok, values} <- attributes(src, MapSet.to_list(scan.attributes)),
         {:ok, from_values} <- scan(Enum.map_join(values, "\n", &elem(&1, 1))) do
      {:ok,
       %{
         scan: scan,
         values: values,
         aliases: MapSet.union(scan.aliases, from_values.aliases),
         named: Map.merge(scan.named, from_values.named, fn _, a, b -> a + b end),
         answered:
           answering(
             src.source,
             src.mod,
             unresolved(scan.calls ++ from_values.calls, src.graph),
             src.uses_copied
           )
       }}
    end
  end

  # The attributes the code reads that the module sets, and those their values read, in source
  # order: each with its value as written and the comment lines glued above it, which explain it.
  defp attributes(src, reads) do
    listed = Attr.list(src.source, module: src.mod)
    set = listed |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    wanted = wanted(src, set, reads, MapSet.new())
    lines = String.split(src.source, "\n")

    set
    |> Enum.filter(&MapSet.member?(wanted, &1))
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, acc} ->
      case Attr.get(src.source, name, module: src.mod) do
        value when is_binary(value) ->
          {:cont, {:ok, acc ++ [{name, value, comment_above(lines, listed[name])}]}}

        {:error, why} ->
          {:halt, {:error, "the moved code reads @#{name}: #{why}"}}
      end
    end)
  end

  defp comment_above(lines, line) do
    n = Menard.Source.comment_lines_above(lines, line - 1)
    lines |> Enum.slice(line - 1 - n, n) |> Enum.map(&String.trim_leading/1)
  end

  defp wanted(_src, _set, [], seen), do: seen

  defp wanted(src, set, [name | rest], seen) do
    if name in set and not MapSet.member?(seen, name) do
      more =
        with value when is_binary(value) <- Attr.get(src.source, name, module: src.mod),
             {:ok, scan} <- scan(value),
             do: MapSet.to_list(scan.attributes),
             else: (_ -> [])

      wanted(src, set, rest ++ more, MapSet.put(seen, name))
    else
      wanted(src, set, rest, seen)
    end
  end

  # -- the destination ------------------------------------------------------

  # A call back to a public function that stays, a public type the source defines, and `__MODULE__`
  # now name the source module: by its last segment, aliased, unless that name already means
  # something else where the code lands. A type is named, not delegated: no stand-in exists for one.
  defp qualify(src, needs, dest) do
    staying = Map.drop(src.graph, src.taking)
    # as the function it reaches: a call that leaves a default out names a smaller arity
    back =
      for {call, meta} <- needs.scan.calls,
          key = Deps.reached(src.graph, call),
          Map.has_key?(staying, key),
          do: {key, meta}

    defined = types(src.module)
    types = for {key, meta} <- needs.scan.types, Map.has_key?(defined, key), do: {key, meta}
    macros = for {key, _} <- back, staying[key].kind in @macros, uniq: true, do: na(key)
    private = for {key, _} <- types, defined[key] == :typep, uniq: true, do: key

    cond do
      macros != [] ->
        {:error,
         "the moved code calls #{Enum.join(macros, ", ")}, a macro that stays in #{src.mod} — move it too"}

      private != [] ->
        {:error, typep_refusal(private, src.mod)}

      true ->
        name_source(src.mod, needs, dest, back, types)
    end
  end

  defp name_source(mod, needs, dest, back, types) do
    ref = source_ref(mod, needs, dest.module)

    patches =
      for({{fun, _}, meta} <- back ++ types, do: name_patch(meta, fun, "#{ref.name}.#{fun}")) ++
        for(meta <- needs.scan.modules, do: name_patch(meta, :__MODULE__, ref.name))

    bare =
      for {_, at, dot} <- needs.own do
        %{
          range: %{
            start: [line: at[:line], column: at[:column]],
            end: [line: at[:line], column: dot[:column] + 1]
          },
          change: ""
        }
      end

    qualified =
      (back |> Enum.map(&na(elem(&1, 0))) |> Enum.uniq() |> Enum.sort()) ++
        (types |> Enum.map(&"@type #{na(elem(&1, 0))}") |> Enum.uniq() |> Enum.sort()) ++
        if(needs.scan.modules == [], do: [], else: ["__MODULE__"])

    {:ok, if(patches == [], do: nil, else: ref), qualified, Menard.Source.patch(dest.code, patches ++ bare)}
  end

  # The types a module defines: `{name, arity} => :type | :typep | :opaque`.
  defp types(module) do
    for {:@, _, [{kind, _, [{:"::", _, [{name, _, args}, _]}]}]} <- Tree.module_body(module),
        kind in [:type, :typep, :opaque],
        into: %{},
        do: {{name, length(List.wrap(args))}, kind}
  end

  # A private type is named nowhere else, so a spec naming it cannot move as written; making it
  # public, or rewriting the spec, is the caller's call.
  defp typep_refusal(private, mod) do
    names = Enum.map_join(private, ", ", &na/1)
    statements = Enum.map_join(private, ", ", fn {name, _} -> "`@typep #{name}`" end)
    them = Enum.map_join(private, ", ", fn {name, _} -> "#{mod}.#{name}()" end)

    "refused, nothing written: the moved @spec names #{names}, a @typep of #{mod}, which no other module " <>
      "can name. Make it a @type first (stmt replace of the module's #{statements}): the spec then names #{them}"
  end

  defp name_patch(meta, name, to) do
    {line, column} = {meta[:line], meta[:column]}
    width = name |> Atom.to_string() |> String.length()
    %{range: %{start: [line: line, column: column], end: [line: line, column: column + width]}, change: to}
  end

  defp source_ref(mod, needs, dest_module) do
    parts = String.split(mod, ".")
    short = List.last(parts)
    there = dest_aliases(dest_module)

    cond do
      match?([_], parts) -> %{name: mod, alias: nil}
      {short, mod} in there -> %{name: short, alias: nil}
      Enum.any?(there, &(elem(&1, 0) == short)) -> %{name: mod, alias: nil}
      short in needs.aliases -> %{name: mod, alias: nil}
      true -> %{name: short, alias: mod}
    end
  end

  defp dest(src, dest, code, needs, ref, module) do
    own = if ref && ref.alias, do: [{:alias, ref.alias, nil}], else: []

    adds =
      src.source
      |> directives(src.mod)
      |> used(needs)
      |> Kernel.++(own)
      |> Enum.sort_by(fn {kind, target, _} -> {Enum.find_index(@directives, &(&1 == kind)), target} end)

    with {:ok, out} <- reduce([code], dest.dest, &Clause.insert_at(&2, module, nil, &1)),
         {:ok, out} <-
           reduce(adds, out, fn {kind, target, args}, acc ->
             Directive.add(acc, kind, target, args: args, module: module)
           end),
         {:ok, out} <-
           reduce(needs.values, out, fn {name, value, _}, acc ->
             Attr.set(acc, name, value, module: module)
           end),
         {:ok, out} <-
           reduce(needs.values, out, fn {name, _, comment}, acc -> commented(acc, name, comment, module) end) do
      {:ok, out, Enum.map(adds, &directive_text/1)}
    end
  end

  # The source's directives the moved code uses: an alias by its name, a require by its module's
  # first or last segment, an import by a call it answers (`answering/3`).
  defp used(directives, needs) do
    Enum.filter(directives, fn
      {:alias, target, args} ->
        short_of(target, args) in needs.aliases

      {:require, target, _} ->
        parts = String.split(target, ".")
        Enum.any?([hd(parts), List.last(parts)], &(&1 in needs.aliases))

      {:import, _, _} = import ->
        import in needs.answered.imports
    end)
  end

  # -- the source after -----------------------------------------------------

  defp source_after(src, dest, needs, delegate) do
    delegated = if delegate, do: Enum.filter(src.named, &(src.graph[&1].kind == :def)), else: []
    ref = dest_ref(src, module_name(dest.module))
    lines = String.split(src.source, "\n")

    replace =
      Map.new(delegated, fn key ->
        [{a, _} = first | _] = src.spans[key]
        line = Enum.at(lines, a)
        indent = String.duplicate(" ", String.length(line) - String.length(String.trim_leading(line)))

        {first,
         Enum.map_join(delegate(key, src.graph[key].nodes, ref.name, src.taking), "\n\n", &(indent <> &1))}
      end)

    out = Clause.cut(src.source, Enum.flat_map(src.taking, &src.spans[&1]), replace)

    with {:ok, out, called?} <- there(out, src, ref),
         alias_it = if((delegated != [] or called?) and ref.alias, do: [ref.alias], else: []),
         {:ok, out} <- reduce(alias_it, out, &Directive.add(&2, :alias, &1, module: src.mod)),
         {:ok, out} <- unread(out, src, needs),
         {:ok, out} <- unaliased(out, src),
         {:ok, out} <- unrequired(out, src),
         {:ok, out} <- unimported(out, src, needs) do
      {:ok, out, delegated}
    end
  end

  defp dest_ref(src, dest_mod) do
    parts = String.split(dest_mod, ".")
    short = List.last(parts)

    mine =
      src.source
      |> directives(src.mod)
      |> Enum.find(fn {kind, target, args} -> kind == :alias and short_of(target, args) == short end)

    cond do
      match?([_], parts) -> %{name: dest_mod, alias: nil}
      match?({:alias, ^dest_mod, _}, mine) -> %{name: short, alias: nil}
      mine != nil -> %{name: dest_mod, alias: nil}
      short in module_aliases(src.module) -> %{name: dest_mod, alias: nil}
      true -> %{name: short, alias: dest_mod}
    end
  end

  # `defdelegate name(args), to: Dest`: each argument named from a clause that names it — a variable,
  # else a struct's module (`%User{}` is `user`), else `argN` — with the default the function gave
  # it: a delegate's head carries defaults, and its one head covers every arity they make. A default
  # is evaluated where the delegate is, so one calling code that moved (`opts \\ defaults()`, a
  # helper that may be private there) cannot be copied: each arity delegates to the same arity
  # instead, whose default is evaluated in the destination.
  defp delegate({name, 0}, _nodes, to, _taking), do: ["defdelegate #{name}, to: #{to}"]

  defp delegate({name, arity}, nodes, to, taking) do
    heads = Enum.map(nodes, fn {_kind, _, [head | _]} -> head_args(head) end)

    args =
      0..(arity - 1)//1
      |> Enum.map(fn i ->
        at = Enum.map(heads, &Enum.at(&1, i))
        default = Enum.find_value(at, &default/1)
        {Enum.find_value(at, &var_name/1) || Enum.find_value(at, &struct_name/1) || "arg#{i + 1}", default}
      end)
      |> unique()

    if Enum.any?(args, fn {_var, default} -> default && calls_any?(default, taking) end) do
      per_arity(name, args, to)
    else
      args =
        Enum.map_join(args, ", ", fn
          {var, nil} -> var
          {var, default} -> "#{var} \\\\ #{Source.render(default)}"
        end)

      ["defdelegate #{name}(#{args}), to: #{to}"]
    end
  end

  defp head_args({:when, _, [call | _]}), do: head_args(call)
  defp head_args({_name, _, args}) when is_list(args), do: args
  defp head_args(_head), do: []

  defp default({:\\, _, [_arg, default]}), do: default
  defp default(_arg), do: nil

  # One delegate per arity the defaults make, each passing what it is given: every argument without
  # a default, and the defaulted ones from the left as the arity has room, as Elixir fills them.
  defp per_arity(name, args, to) do
    required = Enum.count(args, &(elem(&1, 1) == nil))

    for k <- required..length(args) do
      {kept, _} =
        Enum.flat_map_reduce(args, k - required, fn
          {var, nil}, left -> {[var], left}
          {var, _default}, left when left > 0 -> {[var], left - 1}
          _arg, 0 -> {[], 0}
        end)

      if kept == [],
        do: "defdelegate #{name}, to: #{to}",
        else: "defdelegate #{name}(#{Enum.join(kept, ", ")}), to: #{to}"
    end
  end

  defp calls_any?(ast, keys) do
    ast
    |> Macro.prewalk(&Deps.as_call/1)
    |> Macro.prewalker()
    |> Enum.any?(fn
      {fun, _, args} when is_atom(fun) and is_list(args) -> {fun, length(args)} in keys
      _node -> false
    end)
  end

  defp var_name({:\\, _, [arg, _]}), do: var_name(arg)
  defp var_name({:=, _, [left, right]}), do: var_name(left) || var_name(right)

  defp var_name({name, _, ctx}) when is_atom(name) and is_atom(ctx) do
    text = Atom.to_string(name)
    if String.starts_with?(text, "_"), do: nil, else: text
  end

  defp var_name(_arg), do: nil

  defp struct_name({:\\, _, [arg, _]}), do: struct_name(arg)
  defp struct_name({:=, _, [left, right]}), do: struct_name(left) || struct_name(right)

  defp struct_name({:%, _, [{:__aliases__, _, parts}, _]}) do
    case List.last(parts) do
      last when is_atom(last) -> last |> Atom.to_string() |> Macro.underscore()
      _ -> nil
    end
  end

  defp struct_name(_arg), do: nil

  # two positions one name would be one variable twice: the later one is numbered
  defp unique(args) do
    args
    |> Enum.with_index(1)
    |> Enum.map_reduce(MapSet.new(), fn {{var, default}, i}, seen ->
      var = if MapSet.member?(seen, var), do: "#{var}#{i}", else: var
      {{var, default}, MapSet.put(seen, var)}
    end)
    |> elem(0)
  end

  # An attribute the moved code took that the source no longer reads goes, and the comment glued
  # above it with it: set and never used warns, and the comment would explain nothing.
  defp unread(out, src, needs) do
    with {:ok, module} <- scope(out, src.mod) do
      reads =
        module
        |> Macro.prewalker()
        |> Enum.flat_map(fn
          {:@, _, [{name, _, ctx}]} when is_atom(name) and is_atom(ctx) -> [name]
          _ -> []
        end)

      needs.values
      |> Enum.map(&elem(&1, 0))
      |> Enum.reject(&(&1 in reads))
      |> reduce(out, &drop_attribute(&2, &1, src.mod))
    end
  end

  defp drop_attribute(source, name, mod), do: Attr.delete(source, name, module: mod)

  # the attribute's comment, above it where it lands
  defp commented(source, _name, [], _module), do: source

  defp commented(source, name, comment, module) do
    line = source |> Attr.list(module: module) |> Keyword.fetch!(name)
    {head, tail} = source |> String.split("\n") |> Enum.split(line - 1)
    [at | _] = tail
    indent = String.duplicate(" ", String.length(at) - String.length(String.trim_leading(at)))
    Enum.join(head ++ Enum.map(comment, &(indent <> &1)) ++ tail, "\n")
  end

  # An alias the source used before the move and does not after goes: an unused alias warns.
  defp unaliased(out, src) do
    with {:ok, module} <- scope(out, src.mod) do
      before = module_aliases(src.module)
      now = module_aliases(module)

      out
      |> directives(src.mod)
      |> Enum.filter(fn {kind, target, args} ->
        kind == :alias and short_of(target, args) in before and short_of(target, args) not in now
      end)
      |> reduce(out, fn {:alias, target, _}, acc -> unalias(acc, target, src.mod) end)
    end
  end

  # A require the source used before the move and does not after goes: an unused require warns.
  defp unrequired(out, src) do
    with {:ok, module} <- scope(out, src.mod) do
      {before, now} = {spelled_outside_directives(src.module), spelled_outside_directives(module)}

      out
      |> directives(src.mod)
      |> Enum.filter(fn {kind, target, _} ->
        kind == :require and names?(before, target) and not names?(now, target)
      end)
      |> reduce(out, fn {:require, target, _}, acc ->
        Directive.remove(acc, :require, target, module: src.mod)
      end)
    end
  end

  # a require is used by its module's first or last segment, as `used/2` reads it
  defp names?(names, target) do
    parts = String.split(target, ".")
    Enum.any?([hd(parts), List.last(parts)], &(&1 in names))
  end

  defp spelled_outside_directives(module) do
    module
    |> Tree.module_body()
    |> Enum.reject(&match?({kind, _, _} when kind in @directives, &1))
    |> Macro.prewalker()
    |> Enum.flat_map(fn
      {:__aliases__, _, [first | _] = parts} when is_atom(first) ->
        Enum.map([first, List.last(parts)], &to_string/1)

      _ ->
        []
    end)
    |> Enum.uniq()
  end

  # one of an `alias A.{B, C}` leaves its line; one of an `alias A.{B, C}, opts` stays, as the
  # options speak for every member
  defp unalias(source, target, mod) do
    with {:error, _} <- Directive.remove(source, :alias, target, module: mod), do: source
  end

  # An import the moved code used that nothing left calls into goes: an unused import warns, unless
  # it says `warn: false`. Which import answers a call is decided as for the move (`answering/3`):
  # one the AST cannot tie to a call stays, as the call may be its.
  defp unimported(out, src, needs) do
    with {:ok, module} <- scope(out, src.mod) do
      {_, calls} =
        module
        |> Macro.prewalk(&Deps.as_call/1)
        |> Macro.prewalk([], fn
          {fun, meta, args} = node, acc when is_atom(fun) and is_list(args) ->
            {node, [{{fun, length(args)}, meta} | acc]}

          node, acc ->
            {node, acc}
        end)

      kept = answering(out, src.mod, unresolved(calls, Deps.graph(module)), nil).imports

      out
      |> directives(src.mod)
      |> Enum.filter(fn {kind, _, args} = import ->
        kind == :import and import in needs.answered.imports and import not in kept and not quiet?(args)
      end)
      |> reduce(out, fn {:import, target, _}, acc ->
        Directive.remove(acc, :import, target, module: src.mod)
      end)
    end
  end

  # -- directives -----------------------------------------------------------

  # The module's alias/import/require lines, one per target: `{kind, "Full.Name", args_as_written}`.
  defp directives(source, mod) do
    case scope(source, mod) do
      {:ok, module} -> module |> Tree.module_body() |> Enum.flat_map(&directive_of(&1, source, mod))
      _ -> []
    end
  end

  defp directive_of({kind, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, subs}]}, _source, mod)
       when kind in @directives,
       do: for({:__aliases__, _, p} <- subs, do: {kind, Menard.Source.alias_name(base ++ p, mod), nil})

  defp directive_of({kind, _, [{:__aliases__, _, parts} | rest]} = node, source, mod)
       when kind in @directives do
    args =
      if rest != [] do
        source
        |> Menard.Source.slice(Sourceror.get_range(node))
        |> String.split(",", parts: 2)
        |> List.last()
        |> String.trim()
      end

    [{kind, Menard.Source.alias_name(parts, mod), args}]
  end

  defp directive_of(_node, _source, _mod), do: []

  # Which imports answer `calls`, the calls neither the module nor Kernel does. An `only:` import
  # answers its list, exactly. What an import without one brings, or a `use`, the AST cannot say:
  # such an import is taken to answer the rest only when it is the one directive that could, and
  # otherwise none is, and the rest is `open`, with the directives it may come from. A created test
  # module gets the source's `use` lines copied (`uses_copied`), so they are not what is missing:
  # with no bare import either, the rest is theirs to answer there as it was here, and none is open.
  defp answering(source, mod, calls, uses_copied) do
    {bare, listed} =
      source
      |> directives(mod)
      |> Enum.filter(&(elem(&1, 0) == :import))
      |> Enum.split_with(&(only(elem(&1, 2)) == nil))

    answers? = fn {:import, _, args}, call -> call in only(args) end
    by_list = Enum.filter(listed, fn import -> Enum.any?(calls, &answers?.(import, &1)) end)
    open = Enum.reject(calls, fn call -> Enum.any?(listed, &answers?.(&1, call)) end)
    uses = if uses_copied, do: [], else: uses(source, mod)

    case {open, bare, uses} do
      {[], _, _} -> %{imports: by_list, open: [], from: []}
      {_, [one], []} -> %{imports: by_list ++ [one], open: [], from: []}
      {_, [], []} when uses_copied -> %{imports: by_list, open: [], from: []}
      _ -> %{imports: by_list, open: open, from: uses ++ Enum.map(bare, &directive_text/1)}
    end
  end

  # The module's `use` lines, as written.
  defp uses(source, mod) do
    case scope(source, mod) do
      {:ok, module} ->
        for {:use, _, [_ | _]} = node <- Tree.module_body(module),
            do: Menard.Source.slice(source, Sourceror.get_range(node))

      _ ->
        []
    end
  end

  defp only(nil), do: nil

  defp only(args) do
    case Code.string_to_quoted("[#{args}]") do
      {:ok, opts} when is_list(opts) -> if Keyword.keyword?(opts) and is_list(opts[:only]), do: opts[:only]
      _ -> nil
    end
  end

  defp quiet?(nil), do: false
  defp quiet?(args), do: args |> String.replace(" ", "") |> String.contains?("warn:false")

  # the destination's aliases as `{name, "Full.Name"}`
  defp dest_aliases(module) do
    for {:alias, _, [{:__aliases__, _, parts} | rest]} <- Tree.module_body(module) do
      full = Menard.Source.alias_name(parts)
      {short_of(full, if(rest != [], do: Source.render(hd(rest)))), full}
    end
  end

  # Every first segment a module's body names outside its alias lines: what its aliases are used for.
  defp module_aliases(module) do
    module
    |> Tree.module_body()
    |> Enum.reject(&match?({:alias, _, _}, &1))
    |> Macro.prewalker()
    |> Enum.flat_map(fn
      {:__aliases__, _, [first | _]} when is_atom(first) -> [Atom.to_string(first)]
      _ -> []
    end)
    |> Enum.uniq()
  end

  defp short_of(target, args) when is_binary(args) do
    case Regex.run(~r/as:\s*([A-Z][\w.]*)/, args) do
      [_, as] -> as
      nil -> short_of(target, nil)
    end
  end

  defp short_of(target, _args), do: target |> String.split(".") |> List.last()

  defp directive_text({kind, target, nil}), do: "#{kind} #{target}"
  defp directive_text({kind, target, args}), do: "#{kind} #{target}, #{args}"

  # -- shapes ---------------------------------------------------------------

  defp scope(source, mod) do
    with {:ok, ast} <- parse(source), do: Tree.module_scope(ast, mod)
  end

  defp in_order(graph), do: graph |> Map.keys() |> Enum.sort_by(&line(graph, &1))
  defp line(graph, key), do: graph[key].nodes |> hd() |> Tree.start_line()
  defp na({name, arity}), do: "#{name}/#{arity}"

  defp module_name({:defmodule, _, [{:__aliases__, _, parts} | _]}), do: Menard.Source.alias_name(parts)

  defp reduce(items, source, fun) do
    Enum.reduce_while(items, {:ok, source}, fn item, {:ok, acc} ->
      case fun.(item, acc) do
        out when is_binary(out) -> {:cont, {:ok, out}}
        error -> {:halt, error}
      end
    end)
  end

  # -- files ----------------------------------------------------------------

  defp apart(file, file), do: {:error, "the destination is the file itself — name another"}
  defp apart(_file, _dest), do: :ok

  defp with_moduledoc(dest, doc) when doc in [nil, ""], do: dest

  defp with_moduledoc(dest, doc) do
    [first, rest] = String.split(dest, "\n", parts: 2)
    "#{first}\n  @moduledoc #{inspect(doc)}\n\n#{rest}"
  end

  # Each call still naming a moved function: in the source, where nothing stands in for it now, and
  # in lib/ and test/ by the source module's name.
  defp left(root, file, moved) do
    source = File.read!(file)

    case scope(source, nil) do
      {:ok, {:defmodule, _, [{:__aliases__, _, parts} | _]}} ->
        mod = Menard.Source.alias_name(parts)
        moved |> Enum.flat_map(&Menard.Find.left(root, file, source, "#{mod}.#{&1}")) |> folded()

      _ ->
        []
    end
  end

  defp dest_source(file, dest, as, moduledoc) do
    cond do
      File.exists?(dest) and moduledoc not in [nil, ""] ->
        {:error,
         "#{dest} exists: moduledoc is for a module the move creates — attr set changes its @moduledoc"}

      File.exists?(dest) ->
        {:ok, File.read!(dest), nil}

      as not in [nil, ""] ->
        {:ok, "defmodule #{as} do\nend\n", as}

      true ->
        derived(file, dest)
    end
  end

  defp derived(file, dest) do
    with {:ok, mod} <- derive_module(file, dest),
         :ok <- unused(mod, dest) do
      {:ok, "defmodule #{mod} do\nend\n", mod}
    else
      :error ->
        {:error, "#{dest} does not exist and is not inside a mix project — name it with --as Mod.Name"}

      taken ->
        taken
    end
  end

  # What a generator would have called it: `lib/my_app/foo/bar.ex` is `MyApp.Foo.Bar`, relative to
  # the nearest mix.exs, with `lib/` or `test/` dropped. A prefix the source module carries past its
  # own path (`MyApp.TelemetryCapture` at `lib/telemetry_capture.ex`) the new module takes too.
  defp derive_module(file, path) do
    with {:ok, derived} <- by_path(path), do: {:ok, prefix(file) <> derived}
  end

  defp prefix(file) do
    with {:ok, derived} <- by_path(file),
         [mod | _] <- Menard.Module.list(File.read!(file)),
         true <- String.ends_with?(mod, "." <> derived) do
      String.trim_trailing(mod, derived)
    else
      _ -> ""
    end
  end

  # Two test files of one module name both run, the second redefining the first with a warning
  # that fails a build held to none: `test/a/limits_test.exs` beside `test/a/b/limits_test.exs`
  # where the first already names itself `A.B.LimitsTest`.
  defp unused(mod, dest) do
    {:ok, root} = project_root(Path.dirname(dest))

    taken =
      Enum.find(Path.wildcard(Path.join(root, "{lib,test}/**/*.{ex,exs}")), fn file ->
        file |> File.read!() |> String.contains?("defmodule #{mod} do")
      end)

    if taken,
      do:
        {:error,
         "#{dest} would be module #{mod}, which #{Path.relative_to(taken, root)} defines already: " <>
           "name it with as (as: \"Mod.Name\", the CLI's --as), or another path"},
      else: :ok
  end

  defp by_path(path) do
    with {:ok, root} <- project_root(Path.dirname(path)) do
      path
      |> Path.relative_to(root)
      |> String.replace(~r{^(lib|test)/}, "")
      |> String.replace(~r{\.exs?$}, "")
      |> Path.split()
      |> Enum.map_join(".", &Macro.camelize/1)
      |> then(&{:ok, &1})
    end
  end

  defp project_root("/"), do: :error
  defp project_root("."), do: :error

  defp project_root(dir) do
    if File.exists?(Path.join(dir, "mix.exs")),
      do: {:ok, dir},
      else: dir |> Path.dirname() |> project_root()
  end

  defp plan_blocks(source, dest_source, labels, created?) do
    with {:ok, ast} <- parse(source),
         {:ok, mod, module} <- source_module(ast, []),
         body = Tree.module_body(module),
         blocks = for({kind, _, [_ | _]} = n <- body, kind in (@tests ++ @setups), do: {block_key(n), n}),
         {:ok, named} <- labelled(blocks, labels),
         graph = Deps.graph(module, blocks),
         setups = setups(blocks, created?),
         taking = taking(named ++ setups, graph) -- setups,
         :ok <- helpers_unshared(taking, graph),
         dest_source = with_uses(dest_source, body, source, created?),
         {:ok, dest_ast} <- parse(dest_source),
         {:ok, dest_module} <- Tree.module_scope(dest_ast, nil),
         :ok <- not_in(dest_module, Enum.reject(taking, &block_key?/1)),
         {:ok, spans} <- block_spans(source, ast, mod, taking ++ setups),
         lines = String.split(source, "\n"),
         code = Enum.map_join(setups ++ taking, "\n\n", &function_text(lines, spans[&1])),
         src = %{
           source: source,
           mod: mod,
           module: module,
           graph: graph,
           named: named,
           taking: taking,
           spans: spans,
           shared: [],
           uses_copied: created?
         },
         {:ok, plan} <- move(src, %{code: code, dest: dest_source, module: dest_module}, []) do
      {:ok, %{plan | report: block_report(plan.report, named, taking, graph)}}
    end
  end

  # Tests inside a describe move as a describe of their own: the describe is cut in two, the second
  # half holding everything of it but the tests that stay, under a label of the move's own, which
  # moves as any describe does and is given the describe's label back.
  defp out_of_describe(source, _dest_source, labels, nil), do: {:ok, source, labels, & &1}

  defp out_of_describe(source, dest_source, labels, label) do
    with {:ok, ast} <- parse(source),
         {:ok, _mod, module} <- source_module(ast, []),
         {:ok, describe} <- describe_of(Tree.module_body(module), label),
         tests = for({:test, _, [_ | _]} = n <- do_body(describe), do: n),
         {:ok, going} <- tests_of(tests, labels, label) do
      cut(source, dest_source, describe, {tests -- going, going}, {label, labels})
    end
  end

  # every test of it named: the describe's own move
  defp cut(source, _dest_source, _describe, {[], _going}, {label, _labels}), do: {:ok, source, [label], & &1}

  defp cut(source, dest_source, describe, {staying, going}, {label, labels}) do
    with :ok <- no_describe(dest_source, label),
         {:ok, halved} <- halved(source, describe, staying, going, label) do
      {:ok, halved, [label <> @moving], &relabelled(&1, label, labels)}
    end
  end

  defp describe_of(body, label) do
    case for({:describe, _, [l | _]} = n <- body, text(l) == label, do: n) do
      [describe] ->
        {:ok, describe}

      [] ->
        there = for {:describe, _, [l | _]} <- body, do: inspect(text(l))
        {:error, "no describe #{inspect(label)} in this module — there are: #{Enum.join(there, ", ")}"}

      _ ->
        {:error, "#{inspect(label)} labels several describes of this module: relabel one first"}
    end
  end

  defp do_body({_, _, [_ | rest]}) do
    case List.last(rest) do
      [{_do, {:__block__, _, statements}}] -> statements
      [{_do, statement}] -> [statement]
      _ -> []
    end
  end

  defp tests_of(tests, labels, describe) do
    Enum.reduce_while(labels, {:ok, []}, fn label, {:ok, acc} ->
      case test_of(tests, label, describe) do
        {:ok, test} -> {:cont, {:ok, acc ++ [test]}}
        error -> {:halt, error}
      end
    end)
  end

  defp test_of(tests, label, describe) do
    case Enum.filter(tests, fn {_, _, [l | _]} -> text(l) == label end) do
      [test] ->
        {:ok, test}

      [] ->
        there = Enum.map_join(tests, ", ", fn {_, _, [l | _]} -> inspect(text(l)) end)
        {:error, "no test #{inspect(label)} in describe #{inspect(describe)} — there are: #{there}"}

      _ ->
        {:error, "#{inspect(label)} labels several tests of describe #{inspect(describe)}: relabel one first"}
    end
  end

  defp no_describe(dest_source, label) do
    with {:ok, ast} <- parse(dest_source) do
      if Enum.any?(Tree.module_bodies(ast), &match?({:ok, _}, describe_of(&1, label))),
        do:
          {:error,
           "the destination already has a describe #{inspect(label)}, and a module holds one of a label: " <>
             "move them into another file, or relabel one"},
        else: :ok
    end
  end

  defp halved(source, describe, staying, going, label) do
    lines = String.split(source, "\n")
    {first, last} = Tree.line_span(describe)
    {head, rest} = Enum.split(lines, first - 1)
    {own, tail} = Enum.split(rest, last - first + 1)

    without = fn tests ->
      drop = for test <- tests, line <- block_lines(test, lines), into: MapSet.new(), do: line
      for {line, at} <- Enum.with_index(own, first), at not in drop, do: line
    end

    [header | body] = without.(staying)

    if header =~ ~r/^\s*describe .* do$/ do
      moving =
        Regex.replace(~r/describe .* do$/, header, fn _ -> "describe #{inspect(label <> @moving)} do" end)

      {:ok, Enum.join(head ++ without.(going) ++ ["", moving | body] ++ tail, "\n")}
    else
      {:error, "describe #{inspect(label)}'s head is not one line: put it on one first"}
    end
  end

  # a block's lines, 1-based, with the `@tag` and comment lines above it
  defp block_lines(node, lines) do
    {first, last} = Tree.line_span(node)
    above = lines |> Enum.take(first - 1) |> Enum.reverse() |> Enum.take_while(&attached?/1) |> length()
    (first - above)..last
  end

  defp relabelled(plan, label, labels) do
    dest = String.replace(plan.dest, inspect(label <> @moving), inspect(label))
    %{plan | dest: dest, report: %{plan.report | moved: Enum.map(labels, &"test #{inspect(&1)}")}}
  end

  # a block's key in the graph: no function's, as no function is named `#block`
  defp block_key(node), do: {:"#block", Tree.start_line(node)}

  defp block_key?(key), do: match?({:"#block", _}, key)

  defp labelled(blocks, labels) do
    Enum.reduce_while(labels, {:ok, []}, fn label, {:ok, acc} ->
      case label_key(blocks, label) do
        {:ok, key} -> {:cont, {:ok, acc ++ [key]}}
        error -> {:halt, error}
      end
    end)
  end

  defp label_key(blocks, label) do
    case for({key, {kind, _, [l | _]}} <- blocks, kind in @tests, text(l) == label, do: key) do
      [key] ->
        {:ok, key}

      [] ->
        there = for {_, {kind, _, [l | _]}} <- blocks, kind in @tests, do: inspect(text(l))

        inside =
          for {_, {:describe, _, [d | _]} = describe} <- blocks,
              {:test, _, [l | _]} <- do_body(describe),
              text(l) == label,
              do: text(d)

        case inside do
          [describe | _] ->
            {:error,
             "#{inspect(label)} is inside describe #{inspect(describe)}: name it with in " <>
               "(in: #{inspect(describe)}, the CLI's --in)"}

          [] ->
            {:error,
             "no test or describe #{inspect(label)} in this module — there are: #{Enum.join(there, ", ")}"}
        end

      _ ->
        {:error, "#{inspect(label)} labels several tests of this module: relabel one first"}
    end
  end

  defp text(label), do: Menard.Block.label_text(label) || Source.render(label)

  defp helpers_unshared(taking, graph) do
    shared =
      for key <- taking,
          not block_key?(key),
          by = for({k, %{calls: calls}} <- graph, k not in taking, MapSet.member?(calls, key), do: k),
          by != [],
          do: {key, by}

    case shared do
      [] ->
        :ok

      shared ->
        why =
          Enum.map_join(shared, "; ", fn {key, by} ->
            "#{na(key)} by #{Enum.map_join(by, ", ", &what(graph, &1))}"
          end)

        {:error,
         "refused, nothing written: the moved tests call private helpers that stay called here too (#{why}). " <>
           "Move those tests as well, or put the helpers in a test/support module both files import"}
    end
  end

  # a key as a reader knows it: `test "a"`, `setup`, or `name/arity`
  defp what(graph, key) do
    case graph[key].nodes do
      [{kind, _, [label | _]}] when kind in @tests -> "#{kind} #{inspect(text(label))}"
      [{kind, _, _}] when kind in @setups -> "#{kind}"
      _ -> na(key)
    end
  end

  # the setups a created destination copies: the moved tests ran under them
  defp setups(_blocks, false), do: []
  defp setups(blocks, true), do: for({key, {kind, _, _}} <- blocks, kind in @setups, do: key)

  # the source's `use` and `@moduletag` lines, as written, into the module the move creates: the
  # moved tests run under both (a module made with no `@moduletag :tmp_dir` fails every test on its
  # context)
  defp with_uses(dest_source, _body, _source, false), do: dest_source

  defp with_uses(dest_source, body, source, true) do
    lines = String.split(source, "\n")

    text = fn node ->
      {a, b} = Tree.line_span(node)
      lines |> Enum.slice((a - 1)..(b - 1)) |> Enum.join("\n")
    end

    uses = for {:use, _, _} = node <- body, do: text.(node)
    tags = for {:@, _, [{:moduletag, _, [_ | _]}]} = node <- body, do: text.(node)
    [first, rest] = String.split(dest_source, "\n", parts: 2)
    Enum.join([first | uses] ++ tags, "\n") <> "\n" <> rest
  end

  # a block with the `@tag` and comment lines above it; a helper as `clause move` takes it
  defp block_spans(source, ast, mod, keys) do
    lines = String.split(source, "\n")

    Enum.reduce_while(keys, {:ok, %{}}, fn key, {:ok, acc} ->
      case span_of(key, source, ast, lines, mod) do
        {:ok, spans} -> {:cont, {:ok, Map.put(acc, key, spans)}}
        error -> {:halt, error}
      end
    end)
  end

  defp span_of({:"#block", first}, _source, ast, lines, _mod) do
    {_, last} = ast |> Tree.modules() |> find_block(first) |> Tree.line_span()
    above = lines |> Enum.take(first - 1) |> Enum.reverse() |> Enum.take_while(&attached?/1) |> length()
    {:ok, [{first - 1 - above, last - 1}]}
  end

  defp span_of(key, source, _ast, _lines, mod), do: Clause.spans(source, "#{mod}.#{na(key)}")

  defp find_block(modules, line) do
    Enum.find_value(modules, fn {_, module} ->
      Enum.find(Tree.module_body(module), &(Tree.start_line(&1) == line))
    end)
  end

  defp attached?(line) do
    line = String.trim_leading(line)
    String.starts_with?(line, ["#", "@tag ", "@describetag "])
  end

  defp block_report(report, named, taking, graph) do
    %{
      report
      | moved: Enum.map(named, &what(graph, &1)),
        carried: taking |> Enum.reject(&block_key?/1) |> Enum.map(&na/1),
        unresolved:
          Enum.reject(report.unresolved, &(&1 |> String.split("/") |> hd() |> then(fn n -> n in @exunit end)))
    }
    |> Map.drop([:delegated, :published, :qualified])
  end

  # a function a move made public still needs the @doc and @spec the repo's rules ask of one: those
  # of `published` the written sources show without either. Judged in the first source that has it,
  # the destination: a `defdelegate` left in the source has neither, and is not the function
  defp undocumented(published, sources) do
    published |> Enum.uniq() |> Enum.filter(&bare?(sources, &1))
  end

  # asked of an `.ex` alone, as Credo's ModuleDoc asks it: a script's module, a test's, needs none
  defp without_moduledoc(dest, dest_out, module) do
    with ".ex" <- Path.extname(dest),
         {:ok, ast} <- parse(dest_out),
         {:ok, node} <- Tree.module_scope(ast, module),
         false <- Enum.any?(Tree.module_body(node), &match?({:@, _, [{:moduledoc, _, _}]}, &1)) do
      ["#{module_name(node)} (moduledoc)"]
    else
      _ -> []
    end
  end

  defp bare?(sources, name) do
    case Enum.find_value(sources, &written(&1, name)) do
      nil -> false
      code -> not (code =~ ~r/^\s*@doc\b/m and code =~ ~r/^\s*@spec\b/m)
    end
  end

  defp written(source, name) do
    case Clause.get(source, name, nil) do
      {:ok, %{code: code}} -> code
      _ -> nil
    end
  end

  # `public: true`: each moved function a `def` in its new module, as helpers moved into test/support
  # must be
  defp published(dest_out, moved, true), do: reduce(moved, dest_out, &Clause.visibility(&2, &1, :public))
  defp published(dest_out, _moved, _public), do: {:ok, dest_out}

  # five call sites per file, then how many more: callers an `import` of the new module keeps
  # working would otherwise answer sixty lines
  defp folded(lines) do
    counts = Enum.frequencies_by(lines, &file_of/1)

    {kept, _seen} =
      Enum.reduce(lines, {[], %{}}, fn line, {kept, seen} ->
        n = Map.get(seen, file_of(line), 0)
        {if(n < 5, do: [line | kept], else: kept), Map.put(seen, file_of(line), n + 1)}
      end)

    more = for {file, n} <- Enum.sort(counts), n > 5, do: "#{file}: #{n - 5} more calls"
    Enum.reverse(kept) ++ more
  end

  defp file_of(line), do: line |> String.split(":") |> hd()

  # The moved code calls back what stayed, and what stayed calls the moved code: two modules that
  # need each other, said, with the call that takes the rest along
  defp cycle(report, left, file, dest) do
    back = Enum.reject(report.qualified, &(String.starts_with?(&1, "@") or &1 == "__MODULE__"))
    {from, to} = {Path.basename(file), Path.basename(dest)}

    forth? =
      report.delegated != [] or Enum.any?(report.published, &(&1 in report.moved)) or
        Enum.any?(left, &(&1 =~ "#{from}:"))

    if back != [] and forth? do
      "#{to} calls #{Enum.join(back, ", ")} back in #{from}, which calls #{to}: the two modules " <>
        "now need each other. Named in a move, a function goes too, and what stays calls it there"
    end
  end

  # a file's write as its entry in the reply's `changed`
  defp entry(write), do: Map.drop(write, [:did, :note])

  defp root_of(file) do
    with :error <- project_root(Path.dirname(file)),
         do: {:error, "#{file} is not inside a mix project: a module's file is named from its root"}
  end

  defp top_modules({:__block__, _, statements}),
    do:
      for(
        {:defmodule, _, [{:__aliases__, _, parts} | _]} = node <- statements,
        do: {Source.alias_name(parts), node}
      )

  defp top_modules(node), do: top_modules({:__block__, [], [node]})

  # the inverse of `by_path/1`: under the file's own top directory (lib, test), by the module's name
  defp module_file(root, file, name) do
    [top | _] = file |> Path.relative_to(root) |> Path.split()
    Path.join([root, top, Macro.underscore(name) <> Path.extname(file)])
  end

  defp some([], file), do: {:error, "#{file} holds no module to move: each is where its name puts it"}

  defp some(_going, _file), do: :ok

  defp free(going) do
    dests = Enum.map(going, &elem(&1, 1))

    case {Enum.filter(dests, &File.exists?/1), dests -- Enum.uniq(dests)} do
      {[], []} ->
        :ok

      {[], twice} ->
        {:error, "refused, nothing written: two modules name #{Enum.join(Enum.uniq(twice), ", ")}"}

      {there, _} ->
        {:error, "refused, nothing written: #{Enum.join(there, ", ")} exists"}
    end
  end

  defp source_fresh(file, opts) do
    if opts[:version] && opts[:force] != true,
      do: Menard.check_versions([{file, opts[:version]}]),
      else: :ok
  end
end
