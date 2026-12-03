defmodule Menard.Verbs.Clause do
  @moduledoc "The `clause` verbs (`Menard.Verbs`): `replace`, `rewrite`, `delete`, `insert_after`, `insert_before`, `insert_at`, `move`, `visibility`, `spec`, `get`."

  import Menard.Verbs
  alias Menard.Clause

  @verbs ~w(replace rewrite delete insert_after insert_before insert_at move split visibility spec get)

  @doc "The noun, as both doors are made from it (`Menard.Verbs.Noun`)."
  @spec noun() :: Menard.Verbs.Noun.t()
  def noun do
    %{
      name: "clause",
      doc: """
      Edit ONE function or clause. Address it by `name_arity` ("go/1"; "Mod.go/1" where several
      modules define it) and `head`: the clause's CURRENT head as `outline` prints it (args as written;
      guard and parens optional), "" or none for a function's only clause. What it becomes goes in
      `code`. A miss lists the heads that exist; two clauses that share a head are told apart by `nth`.
      An ExUnit `test` is a macro, not a clause: `block` reaches it. `get` with `file` as `FILE:LINE`
      and no `name_arity` reads the function around that line.

      `verb`:
      - `replace`: the clause's body := `code`.
      - `rewrite`: the WHOLE clause, head included, for changed args or a guard: from `total(cart)` to
        `total(cart, rate)` is `name_arity: "total/1"`, `head: "cart"`.
      - `insert_after`, `insert_before`: `code` is a new clause beside this one. `insert_at`: a new
        function with no sibling, into `module`; a `defp` lands with the private functions, a `def`
        with the public ones, unless `at` says.
      - `get`, `delete`: with no `head`, the whole function, every clause, its `@doc` and `@spec` too;
        `delete` answers `left`, each call still to fix.
      - `visibility`: every clause public or private at once.
      - `spec`: `code` is the `@spec` signature; none deletes it.
      - `move`: functions to the file `to`, several at once (`name_arity` a list, or "a/1,b/2"). What
        they need comes along: private helpers, attributes, alias/import/require lines. `delegate: true`
        leaves a `defdelegate` for each public one, so callers keep working; `public: true` makes each
        moved function public in its new module (helpers into test/support). A missing file is created
        (`as` names its module, `moduledoc` its doc). The reply says what moved, what came along
        (`carried`), what was made public (`published`), each call left to fix (`left`) and whether
        the two modules now need each other (`cycle`), each there empty or not; `undocumented` names the destination module where it has no
        `@moduledoc` ("Mod (moduledoc)") and each function it made public that has no `@doc` or
        `@spec` yet.
      - `split`: a module into several in ONE call. `plan` is a list, one `{to, functions, as?,
        moduledoc?}` per new module; all of it is written or none. Each is a `move`, and leaves
        delegates unless `delegate: false`. From the CLI an entry is `DEST=a/1,b/2`, or a JSON
        object in braces when it needs `as` or `moduledoc`:
        `'{"to":"lib/shop/pricing.ex","functions":"total/2","moduledoc":"Prices."}'`.

      `dry_run: true`, on a `move` or a `split`: the reply the call would give (what is carried,
      published, undocumented, left, a `cycle`), worked on a scratch copy, and nothing written.
      """,
      fields: [
        {:version, :string, []},
        {:force, :boolean, []},
        {:verb, :enum,
         [
           values: [
             "replace",
             "rewrite",
             "delete",
             "insert_after",
             "insert_before",
             "insert_at",
             "move",
             "split",
             "visibility",
             "spec",
             "get"
           ],
           required: true
         ]},
        {:file, :string, [required: true]},
        {:name_arity, {:either, {:string, {:list, :string}}}, []},
        {:head, :string, []},
        {:code, :string, []},
        {:module, :string, []},
        {:at, :enum, [values: ["top", "bottom"]]},
        {:visibility, :enum, [values: ["public", "private"]]},
        {:nth, :integer, []},
        {:to, :string, []},
        {:as, :string, []},
        {:moduledoc, :string, []},
        {:delegate, :boolean, []},
        {:public, :boolean, []},
        {:dry_run, :boolean, []},
        {:plan,
         {:list,
          %{
            to: {:required, :string},
            functions: {:required, {:list, :string}},
            as: :string,
            moduledoc: :string
          }}, []}
      ],
      cli: %{
        stdin: [:code],
        shapes: [
          {"get", [:file, {:optional, :name_arity}, {:optional, :head}]},
          {"delete", [:file, :name_arity, {:optional, :head}]},
          {"replace", [:file, :name_arity, :head, :code]},
          {"rewrite", [:file, :name_arity, :head, :code]},
          {"insert_after", [:file, :name_arity, :head, :code]},
          {"insert_before", [:file, :name_arity, :head, :code]},
          {"insert_at", [:file, :module, :code]},
          {"insert_at", [:file, :module, :at, :code]},
          {"move", [:file, :name_arity]},
          {"split", [:file, {:rest, :plan}]},
          {"spec", [:file, :name_arity, {:optional, :code}]},
          {"visibility", [:file, :name_arity, :visibility]}
        ]
      }
    }
  end

  @spec run(Menard.Verbs.params()) :: Menard.Verbs.result()
  # `p[:key]` reads below are a verb's optional parameters (`root`, `module`, `head`, `code`): one
  # not given is nil, by design.
  # a name with no arity, as an agent first writes it: the one function of that name in the file;
  # of several, their arities
  def run(%{verb: "get", file: <<_::binary>> = file, name_arity: <<_::binary>>} = p)
      when byte_size(file) > 4 and binary_part(file, byte_size(file) - 4, 4) == ".zig" do
    with {:ok, path} <- resolve(file, p),
         {:ok, source} <- read(path),
         {:ok, got} <- Menard.ZigOutline.get(source, p.name_arity) do
      {:ok, Map.merge(got, %{file: path, version: Menard.remember(source)})}
    end
  end

  def run(%{name_arity: na, file: file} = p)
      when is_binary(na) and is_binary(file) and not is_map_key(p, :arity_given) do
    with {:ok, p} <- p |> outline_line() |> arity(), do: run(Map.put(p, :arity_given, true))
  end

  # `file` as `FILE:LINE` with no `name_arity`: the function around that line, the shape a stack
  # trace or a failing test hands over
  def run(%{verb: "get", file: file} = p) when not is_map_key(p, :name_arity) or p.name_arity in [nil, ""] do
    case Regex.run(~r/^(.+):(\d+)$/, file || "") do
      [_, path, line] ->
        line = String.to_integer(line)

        with {:ok, path} <- resolve(path, p),
             {:ok, source} <- read(path),
             {:ok, got} <- line_get(path, source, line) do
          {:ok, Map.merge(got, %{file: path, version: Menard.remember(source)})}
        end

      nil ->
        need(p, [:file, :name_arity], "clause get")
    end
  end

  def run(%{verb: "get"} = p) do
    with :ok <- need(p, [:file, :name_arity], "clause get"),
         {:ok, file} <- resolve(p.file, p),
         {:ok, source} <- read(file),
         {:ok, got} <- got(source, p) do
      {:ok, Map.merge(got, %{file: file, version: Menard.remember(source)})}
    end
  end

  # Two files change at once, so neither is written until BOTH edits succeed — a move that half
  # lands is worse than one that does not. `version` is the source file's: the one the edit came from.
  # `name_arity` names one function or several (a list, or comma-separated): a split is a call per
  # new module.
  def run(%{verb: "move"} = p) do
    with :ok <- need(p, [:file, :name_arity, :to], "clause move"),
         {:ok, file} <- resolve(p.file, p),
         {:ok, dest} <- resolve(p.to, p),
         :ok <- fresh(file, p),
         names = Menard.Move.names(p.name_arity),
         {:ok, moved} <-
           on(p, [file, dest], fn at, opts ->
             Menard.Move.run(
               at.(file),
               at.(dest),
               names,
               [
                 as: p[:as],
                 module: p[:module],
                 moduledoc: p[:moduledoc],
                 delegate: p[:delegate] == true,
                 public: p[:public] == true,
                 version: p[:version],
                 force: p[:force] == true
               ] ++ opts
             )
           end) do
      {:ok, dry(Map.put(moved, :did, "move #{Enum.join(names, ", ")} to #{Path.basename(dest)}"), p)}
    end
  end

  # The whole plan or none of it (`Menard.Split`). An entry is the MCP door's object, or the CLI's
  # `DEST=a/1,b/2`.
  def run(%{verb: "split"} = p) do
    with :ok <- need(p, [:file, :plan], "clause split"),
         {:ok, file} <- resolve(p.file, p),
         {:ok, plan} <- plan(p.plan, p),
         :ok <- fresh(file, p),
         {:ok, split} <-
           on(p, [file | Enum.map(plan, & &1.to)], fn at, opts ->
             Menard.Split.run(
               at.(file),
               Enum.map(plan, &%{&1 | to: at.(&1.to)}),
               [delegate: p[:delegate] != false, version: p[:version], force: p[:force] == true] ++ opts
             )
           end) do
      {:ok, dry(split, p)}
    end
  end

  # no head: the whole function, every clause. The reply names each call still left, lib and test,
  # so the agent fixes or deletes those on purpose; tests are never deleted for it.
  # Several at once: `name_arity` a list or `a/1,b/2`, all deleted or none, and `left` the calls to
  # any of them that are still in the file after it, or anywhere else.
  def run(%{verb: "delete"} = p) when not is_map_key(p, :head) or p.head == nil do
    with :ok <- need(p, [:file, :name_arity], "clause delete"),
         names = Menard.Move.names(p.name_arity),
         {:ok, file} <- resolve(p.file, p),
         {:ok, source} <- read(file),
         out when is_binary(out) <- delete_all(source, names),
         {:ok, write} <-
           Menard.write(
             file,
             out,
             [did: "delete #{Enum.join(names, ", ")}, every clause, in #{Path.basename(file)}"] ++ stale(p)
           ) do
      root = p[:root] || Menard.caller_dir()
      left = names |> Enum.flat_map(&Menard.Find.left(root, file, source, &1)) |> Enum.uniq()
      {:ok, write.did |> wrote([write]) |> Map.put(:left, left)}
    end
  end

  def run(%{verb: "insert_at"} = p) do
    with :ok <- need(p, [:file, :code], "clause insert_at"),
         {:ok, at} <- at(p[:at]) do
      edit(p, &"insert_at #{p[:module] || "-"}#{if at, do: " #{at}"} in #{&1}", fn source ->
        Clause.insert_at(source, module(p[:module]), at, p.code)
      end)
    end
  end

  def run(%{verb: verb} = p) when verb in @verbs do
    with :ok <- need(p, [:file, :name_arity], "clause #{verb}"),
         {:ok, want} <- visibility(verb, p[:visibility]) do
      # no head is a function's only clause, as `head: ""` is; among several, that is refused with theirs
      head = p[:head] || ""
      did = &"#{verb} #{p.name_arity}#{if head != "", do: " `#{head}`"} in #{&1}"

      with {:ok, reply} <- edit(p, did, &change(verb, &1, p.name_arity, head, p[:code] || "", want, nth(p))),
           do: {:ok, callers_left(reply, p, want)}
    end
  end

  def run(%{verb: verb}),
    do: {:error, "clause has no verb #{inspect(verb)}: one of #{Enum.join(@verbs, ", ")}"}

  # no verb, and nothing to write: a read (MCP's clause called with a file and a name alone)
  def run(%{file: _, name_arity: _} = p)
      when (not is_map_key(p, :verb) or :erlang.map_get(:verb, p) == nil) and
             (not is_map_key(p, :code) or :erlang.map_get(:code, p) == nil),
      do: run(Map.put(p, :verb, "get"))

  def run(_params), do: {:error, "clause needs verb: one of #{Enum.join(@verbs, ", ")}"}

  # private now: a call from another file is found at the next compile. Named here, as `delete`
  # names what it leaves
  defp callers_left(reply, %{name_arity: na} = p, :private) do
    root = p[:root] || Menard.caller_dir()
    {:ok, file} = resolve(p.file, p)
    own = Path.relative_to(file, root) <> ":"
    left = root |> Menard.Find.left(file, File.read!(file), na) |> Enum.reject(&String.starts_with?(&1, own))
    Map.put(reply, :left, left)
  end

  defp callers_left(reply, _p, _want), do: reply

  defp change("replace", source, na, head, code, _want, opts),
    do: Clause.replace_body(source, na, head, code, opts)

  defp change("rewrite", source, na, head, code, _want, opts),
    do: Clause.rewrite(source, na, head, code, opts)

  defp change("delete", source, na, head, _code, _want, opts), do: Clause.delete(source, na, head, opts)

  defp change("insert_after", source, na, head, code, _want, opts),
    do: Clause.insert_after(source, na, head, code, opts)

  defp change("insert_before", source, na, head, code, _want, opts),
    do: Clause.insert_before(source, na, head, code, opts)

  # every clause of the function at once — a half-flipped one does not compile
  defp change("visibility", source, na, _head, _code, want, _opts), do: Clause.visibility(source, na, want)
  # the function's, not a clause's: no head. `code` is the signature, absent deletes it
  defp change("spec", source, na, _head, code, _want, _opts), do: Clause.spec(source, na, blank(code))

  defp plan(entries, p) do
    Enum.reduce_while(List.wrap(entries), {:ok, []}, fn entry, {:ok, plan} ->
      with {:ok, %{to: to} = entry} <- entry(entry),
           {:ok, dest} <- resolve(to, p) do
        {:cont, {:ok, plan ++ [%{entry | to: dest}]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # the CLI's entry with an `as` or a `moduledoc` is the MCP door's object, as JSON
  defp entry("{" <> _ = json) do
    case JSON.decode(json) do
      {:ok, %{} = entry} -> entry(entry)
      _ -> {:error, "a plan entry in braces is a JSON object, got #{inspect(json)}"}
    end
  end

  defp entry(text) when is_binary(text) do
    # at the last `=`: a path may hold one, the names after it do not
    case Regex.run(~r/^(.+)=([^=]+)$/, text) do
      [_, to, names] -> {:ok, %{to: to, functions: names}}
      _ -> {:error, "a plan entry is DEST=a/1,b/2, got #{inspect(text)}"}
    end
  end

  defp entry(%{} = entry) do
    entry = Map.new(entry, fn {key, value} -> {to_string(key), value} end)

    case entry do
      %{"to" => to, "functions" => names} when is_binary(to) and names not in [nil, [], ""] ->
        {:ok, %{to: to, functions: names, as: entry["as"], moduledoc: entry["moduledoc"]}}

      _ ->
        {:error, "a plan entry needs `to` (the new module's file) and `functions`, got #{inspect(entry)}"}
    end
  end

  defp blank(""), do: nil
  defp blank(code), do: code

  # the core takes atoms only; the doors' input is strings
  defp at(nil), do: {:ok, nil}
  defp at("top"), do: {:ok, :top}
  defp at("bottom"), do: {:ok, :bottom}
  defp at(other), do: {:error, "at must be top or bottom, got #{other}"}

  defp visibility("visibility", "public"), do: {:ok, :public}
  defp visibility("visibility", "private"), do: {:ok, :private}

  defp visibility("visibility", other),
    do: {:error, "visibility must be public or private, got #{inspect(other)}"}

  defp visibility(_verb, _want), do: {:ok, nil}

  defp fresh(file, %{version: version} = p) when is_binary(version) and version != "" do
    if p[:force] == true, do: :ok, else: Menard.check_versions([{file, version}])
  end

  defp fresh(_file, _params), do: :ok

  # A move as it is, or, under `dry_run`, on a scratch copy of `files` and what the move looks
  # around in. `run` is given where a path is (itself, or its copy) and the options that differ.
  defp on(%{dry_run: true} = p, files, run) do
    Menard.Scratch.run(p[:root] || Menard.caller_dir(), files, fn scratch ->
      at = &Path.join(scratch, &1)

      run.(at,
        root: at.(p[:root] || Menard.caller_dir()),
        format_as: &String.replace_prefix(&1, scratch, "")
      )
    end)
  end

  defp on(p, _files, run), do: run.(& &1, root: p[:root])

  # no version of a file that was never written, to pass back on an edit
  defp dry(reply, %{dry_run: true}) do
    reply
    |> unversioned()
    |> Map.put(:dry_run, true)
    |> Map.update!(:did, &("dry run, nothing written: " <> &1))
  end

  defp dry(reply, _p), do: reply

  defp unversioned(%{} = map),
    do: for({key, value} <- map, key not in [:version, :note], into: %{}, do: {key, unversioned(value)})

  defp unversioned(list) when is_list(list), do: Enum.map(list, &unversioned/1)
  defp unversioned(other), do: other

  defp delete_all(source, names) do
    Enum.reduce_while(names, source, fn name, acc ->
      case Clause.delete_function(acc, name) do
        out when is_binary(out) -> {:cont, out}
        error -> {:halt, error}
      end
    end)
  end

  defp arity(%{name_arity: na} = p) do
    with false <- String.contains?(na, ["/", ","]),
         {:ok, file} <- resolve(p.file, p),
         {:ok, source} <- File.read(file),
         {:ok, modules} <- Menard.Outline.run(source) do
      name = na |> String.split(".") |> List.last()
      arities = for m <- all_modules(modules), d <- m.defs, to_string(d.name) == name, uniq: true, do: d.arity

      case arities do
        [one] -> {:ok, %{p | name_arity: "#{na}/#{one}"}}
        [] -> {:ok, p}
        # a read reads them all, as the grep it stands in for did; a write is told to name one
        many when p.verb == "get" -> {:ok, %{p | name_arity: Enum.map_join(many, ",", &"#{na}/#{&1}")}}
        many -> {:error, "#{na} has #{Enum.map_join(many, ", ", &"#{name}/#{&1}")} here: name one"}
      end
    else
      _ -> {:ok, p}
    end
  end

  defp all_modules(modules), do: Enum.flat_map(modules, &[&1 | all_modules(&1.modules)])

  # the outline's own line as the name, `handle_info/2 (:poll, state)`: its name/arity and its head
  defp outline_line(%{name_arity: na} = p) do
    case Regex.run(~r/^(\S+\/\d+)\s+\((.*)\)$/s, na) do
      [_, name, head] ->
        if p[:head] in [nil, ""],
          do: Map.merge(p, %{name_arity: name, head: head}),
          else: %{p | name_arity: name}

      nil ->
        p
    end
  end

  # several modules define it, no head named: a read reads each, as it does each arity of a bare name
  defp got_where(source, p, [_, _ | _] = mods) do
    if p[:head] in [nil, ""],
      do:
        Enum.reduce_while(
          for(mod <- mods, do: "#{mod}.#{p.name_arity}"),
          {:ok, %{functions: []}},
          &got_one(source, &1, &2)
        ),
      else: Clause.get(source, p.name_arity, p[:head], nth(p))
  end

  defp got_where(source, p, _mods), do: Clause.get(source, p.name_arity, p[:head], nth(p))

  defp got_one(source, na, {:ok, acc}) do
    case Clause.get(source, na, nil, []) do
      {:ok, got} -> {:cont, {:ok, %{functions: acc.functions ++ [Map.put(got, :name_arity, na)]}}}
      error -> {:halt, error}
    end
  end

  # one function, or each of several arities (`go/1,go/2`, a bare name's)
  defp line_get(path, source, line) do
    if Path.extname(path) == ".zig" do
      Menard.ZigOutline.at(source, line)
    else
      with {:ok, name_arity} <- Clause.spanning(source, line, Path.basename(path)),
           {:ok, got} <- Clause.get(source, name_arity, nil, []),
           do: {:ok, Map.put(got, :name_arity, name_arity)}
    end
  end

  defp got(source, p) do
    case String.split(p.name_arity, ",") do
      [_one] ->
        got_where(source, p, Clause.modules_defining(source, p.name_arity))

      names ->
        Enum.reduce_while(names, {:ok, %{functions: []}}, &got_one(source, &1, &2))
    end
  end
end
