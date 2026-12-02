defmodule Menard.Source do
  @moduledoc """
  The bytes of a file and the ranges in them: `parse/1`, `range/2` (Sourceror's columns,
  corrected), `patch/3`. `Menard.Tree` owns the walks of the AST those ranges come from. Public
  because Tree's docs name it: hidden, every mention was a docs warning on `hex.publish`.
  """

  @mates %{"(" => ")", "[" => "]", "{" => "}", "<" => ">"}

  @doc """
  The dotted name an `{:__aliases__, _, parts}` spells. `__MODULE__` is an AST node, not an atom,
  so it becomes `current` when the enclosing module is known and stays `__MODULE__` when not.
  """
  @spec alias_name([atom() | Macro.t()], String.t() | nil) :: String.t()
  def alias_name(parts, current \\ nil) do
    Enum.map_join(parts, ".", fn
      {:__MODULE__, _meta, _ctx} -> current || "__MODULE__"
      part -> to_string(part)
    end)
  end

  @doc "The source text a range covers."
  @spec slice(String.t(), Sourceror.Range.t()) :: String.t()
  def slice(source, %{start: [line: a, column: ca], end: [line: b, column: cb]}) do
    case source |> String.split("\n") |> Enum.slice((a - 1)..(b - 1)) do
      [] ->
        ""

      [one] ->
        String.slice(one, ca - 1, cb - ca)

      [first | rest] ->
        {mid, [last]} = Enum.split(rest, -1)
        Enum.join([String.slice(first, (ca - 1)..-1//1) | mid] ++ [String.slice(last, 0, cb - 1)], "\n")
    end
  end

  @doc "`text` with the indent its lines share removed."
  @spec dedent(String.t()) :: String.t()
  def dedent(text) do
    pad =
      text
      |> String.split("\n")
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.map(&(String.length(&1) - String.length(String.trim_leading(&1))))
      |> Enum.min(fn -> 0 end)

    text |> String.split("\n") |> Enum.map_join("\n", &String.slice(&1, pad..-1//1))
  end

  @doc """
  `range` with its end corrected on its last line. Sourceror ends a node that closes a line — a
  heredoc, a bare literal like `false` — a column past the line's end, and a patch over that eats
  the newline; it ends an INTERPOLATED heredoc inside its closing quotes, and a patch over that
  leaves quotes behind.
  """
  @spec clamp(Sourceror.Range.t(), String.t()) :: Sourceror.Range.t()
  def clamp(%{end: [line: b, column: c]} = range, source) do
    line = source |> String.split("\n") |> Enum.at(b - 1, "")

    c =
      case Regex.run(~r/^\s*("""|''')/, line) do
        [closing, _delimiter] -> max(c, String.length(closing) + 1)
        nil -> c
      end

    %{range | end: [line: b, column: line |> String.length() |> Kernel.+(1) |> min(c) |> off_blanks(line)]}
  end

  @doc """
  `code` placed at `indent`: its first line bare (a patch starts at the column), every later line
  at `indent` — after dropping the indent those lines already share, so code sliced from a file
  (first line bare, the rest still indented) is not indented twice. Blank lines stay blank.
  """
  @spec reindent(String.t(), String.t()) :: String.t()
  def reindent(code, indent) do
    case code |> String.trim() |> String.split("\n") do
      [one] ->
        one

      [first | rest] ->
        # A line inside a multi-line string, sigil or heredoc is part of its value: moving it changes
        # the program. Only the lines of code around them move.
        content = code |> String.trim() |> literal_lines()
        lines = Enum.with_index(rest, 2)
        movable = for {line, i} <- lines, i not in content, do: line

        # Already at or past `indent`: placed for here, and left as it is. Dropping the indent they
        # share assumed the shallowest sat at the base, and pulled lines left when every one sat deeper.
        shift = shared_indent(movable)

        rest =
          if shift >= String.length(indent),
            do: rest,
            else: Enum.map(lines, &move_code(&1, content, shift, indent))

        Enum.join([first | rest], "\n")
    end
  end

  @doc """
  `position` (`[line: l, column: c]`) moved to the end of its line when only blanks or a `#`
  comment follow it, so text inserted there lands after the comment; as it is when code follows.
  """
  @spec line_end(String.t(), keyword()) :: keyword()
  def line_end(source, [line: line, column: column] = position) do
    text = source |> String.split("\n") |> Enum.at(line - 1, "")
    tail = String.slice(text, (column - 1)..-1//1)

    if String.trim(tail) == "" or String.starts_with?(String.trim_leading(tail), "#"),
      do: [line: line, column: String.length(String.trim_trailing(text, "\r")) + 1],
      else: position
  end

  @doc """
  `source` parsed by Sourceror, or `{:error, "not parseable …"}`. The last result is kept in the
  process dictionary: one verb finds a clause, then a statement in it, then patches — all over the
  same bytes — and the parse was most of each call's cost.
  """
  @spec parse(String.t()) :: {:ok, Macro.t()} | {:error, String.t()}
  def parse(source) do
    case Process.get(__MODULE__) do
      {^source, result} ->
        result

      _ ->
        result =
          case quoted(source) do
            {:ok, ast} -> {:ok, ast}
            {:error, reason} -> {:error, unparseable(source, reason)}
          end

        Process.put(__MODULE__, {source, result})
        result
    end
  end

  @doc """
  `Sourceror.parse_string/1`, on all of Elixir. Sourceror raises on a literal with a comment on a
  line after it (`[a: 1]\\n# c`, a whole `.formatter.exs`): it hangs the comment on the block's last
  argument, and a literal's block has the literal for it. Such comments are left out of the AST;
  every position before them holds, and a patch keeps them, being of the source's bytes.
  """
  @spec quoted(String.t()) :: {:ok, Macro.t()} | {:error, term()}
  def quoted(code) do
    code |> parse_string() |> grapheme_columns(code)
  end

  @doc """
  Why `content` did not parse, for a reply: the parser's line and message, then that line and the
  one before it, where the slip usually is. The text was never written, so the caller has nothing
  else to look at.
  """
  @spec unparseable(String.t(), term()) :: String.t()
  def unparseable(content, {meta, {prefix, suffix}, token}),
    do: "not parseable at line #{line(meta)}: #{prefix}#{token}#{suffix}" <> excerpt(content, line(meta))

  def unparseable(content, {meta, message, token}),
    do: "not parseable at line #{line(meta)}: #{message}#{token}" <> excerpt(content, line(meta))

  def unparseable(_content, reason), do: "not parseable — #{inspect(reason)}"

  @doc """
  `source` with `range` replaced by `change`, the change's bytes as given: Sourceror's own
  reindenting is off, since every verb places its text at the column it means (`reindent/2`).
  """
  @spec patch(String.t(), Sourceror.Range.t(), String.t()) :: String.t()
  def patch(source, range, change), do: patch(source, [%{range: range, change: change}])

  @doc "Several patches at once, each `%{range, change}`, in one pass; none leaves `source` as it is."
  @spec patch(String.t(), [%{range: Sourceror.Range.t(), change: String.t()}]) :: String.t()
  def patch(source, []), do: source

  def patch(source, patches) do
    # Sourceror's newline split matches "\r" before "\r\n", so a CRLF counts as two lines
    if String.contains?(source, "\r\n") do
      lf = String.replace(source, "\r\n", "\n")
      patched = patch_lf(lf, Enum.map(patches, &%{&1 | change: String.replace(&1.change, "\r\n", "\n")}))
      restore_endings(source, lf, patched)
    else
      patch_lf(source, patches)
    end
  end

  @doc "`source` without lines `a` through `b` (1-based, inclusive)."
  @spec delete_lines(String.t(), pos_integer(), pos_integer()) :: String.t()
  def delete_lines(source, a, b), do: delete_lines(source, [{a, b}])

  @doc "`source` without each of `spans`, `{first, last}` line numbers (1-based, inclusive)."
  @spec delete_lines(String.t(), [{pos_integer(), pos_integer()}]) :: String.t()
  def delete_lines(source, spans) do
    source
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reject(fn {_text, i} -> Enum.any?(spans, fn {a, b} -> i >= a and i <= b end) end)
    |> Enum.map_join("\n", &elem(&1, 0))
  end

  @doc "How many `#` comment lines sit directly above zero-based line `i` — the why glued to what follows."
  @spec comment_lines_above([String.t()], non_neg_integer()) :: non_neg_integer()
  def comment_lines_above(lines, i) do
    lines
    |> Enum.take(i)
    |> Enum.reverse()
    |> Enum.take_while(&String.starts_with?(String.trim_leading(&1), "#"))
    |> length()
  end

  @doc """
  `range` grown upward over the `#` comment lines directly above it, when `code` opens with a
  comment of its own: a new body that restates the comment above the old body's first statement
  replaces it, where a body's range alone left it and wrote it twice. Otherwise `range` as it is.
  """
  @spec with_leading_comments(Sourceror.Range.t(), String.t(), String.t()) :: Sourceror.Range.t()
  def with_leading_comments(%{start: [line: line, column: _]} = range, source, code) do
    lines = String.split(source, "\n")

    above =
      lines
      |> Enum.take(line - 1)
      |> Enum.reverse()
      |> Enum.take_while(&String.starts_with?(String.trim_leading(&1), "#"))

    if above != [] and code |> String.trim_leading() |> String.starts_with?("#") do
      first = line - length(above)
      text = Enum.at(lines, first - 1)

      %{
        range
        | start: [line: first, column: String.length(text) - String.length(String.trim_leading(text)) + 1]
      }
    else
      range
    end
  end

  @doc """
  `node`'s range as the verbs patch it: Sourceror's, corrected where it is wrong, then `clamp/2`ed.
  It starts `__MODULE__.Docs.go()` after the `__MODULE__`, which left `__MODULE__` behind a patch
  and made the statement unreachable by what is written: the true start is the earliest position
  any node inside carries. nil where Sourceror has no range.
  """
  @spec range(Macro.t(), String.t()) :: Sourceror.Range.t() | nil
  def range(node, source) do
    case Sourceror.get_range(node) do
      nil -> nil
      range -> range |> earliest_start(node) |> clamp(source) |> past_strings(node, source)
    end
  end

  @doc """
  The Elixir in a `~H` sigil node: each `{…}` (braces counted) and `<%… %>`, as `{line, column,
  text}`, the text exactly as written between the delimiters. ~H is a string to the AST, so this
  is the only way into what its expressions call.
  """
  @spec heex_expressions(String.t(), Macro.t()) :: [{pos_integer(), pos_integer(), String.t()}]
  def heex_expressions(source, node) do
    %{start: [line: a, column: ca], end: [line: b, column: _]} = Sourceror.get_range(node)

    gs =
      source
      |> String.split("\n")
      |> Enum.slice((a - 1)..(b - 1)//1)
      |> Enum.join("\n")
      |> String.graphemes()
      |> Enum.drop(ca - 1)

    for {from, to} <- heex_regions(Enum.with_index(gs), :markup, nil, []) do
      {line, column} = advance({a, ca}, gs |> Enum.take(from) |> Enum.join())
      {line, column, gs |> Enum.slice(from, to - from) |> Enum.join()}
    end
  end

  @doc "The `{line, column}` just past `text`, written from `{line, column}`."
  @spec advance({pos_integer(), pos_integer()}, String.t()) :: {pos_integer(), pos_integer()}
  def advance({line, column}, text) do
    case String.split(text, "\n") do
      [one] -> {line, column + String.length(one)}
      many -> {line + length(many) - 1, String.length(List.last(many)) + 1}
    end
  end

  @doc """
  `code` placed at column `col`, its first line too: `reindent/2` with the indent in front, so a blank
  line stays blank and the lines of a multi-line string stay where its value has them.
  """
  @spec indented(String.t(), pos_integer()) :: String.t()
  def indented(code, col) do
    indent = String.duplicate(" ", col - 1)
    indent <> reindent(code, indent)
  end

  @doc """
  `ast`, which `parse` made of `code`, with the columns of a parse in graphemes. The tokenizer counts
  an identifier's codepoints but a string's graphemes, and Sourceror ends a node by adding a
  grapheme count to its start and patches and slices by graphemes: a decomposed `é` in an
  identifier moves every column after it on its line. Parsing `code` with each grapheme cut to its
  first codepoint gives the columns every consumer counts in; they are copied onto `ast`.
  """
  @spec graphemes(Macro.t(), String.t(), (String.t() -> {:ok, Macro.t()} | term())) :: Macro.t()
  def graphemes(ast, code, parse) do
    cut = code |> String.split("\n") |> Enum.map_join("\n", &first_codepoints/1)

    with true <- cut != code,
         {:ok, cut_ast} <- parse.(cut),
         {:ok, same} <- copy_metas(ast, node_metas(cut_ast)) do
      same
    else
      _ -> ast
    end
  end

  @doc """
  The comments of `code` (`Code.string_to_quoted_with_comments/2`) with columns in graphemes, as
  `graphemes/3` gives the AST's: each comment's place is from the cut parse, its text its own.
  """
  @spec comments(String.t()) :: [map()]
  def comments(code) do
    {:ok, _ast, own} = Code.string_to_quoted_with_comments(code, emit_warnings: false)
    cut = code |> String.split("\n") |> Enum.map_join("\n", &first_codepoints/1)

    with true <- cut != code,
         {:ok, _ast, cuts} <- Code.string_to_quoted_with_comments(cut, emit_warnings: false),
         true <- length(cuts) == length(own) do
      Enum.zip_with(cuts, own, &%{&1 | text: &2.text})
    else
      _ -> own
    end
  end

  @doc """
  `Sourceror.to_string/2` with no `locals_without_parens` of the cwd's. Left to itself Sourceror
  reads the cwd's `.formatter.exs` on every call (`Mix.Tasks.Format`, through the VM's file
  server): in the server that is menard's own, never the host's, and under load it stalls. The
  host's formatter restyles every write anyway.
  """
  @spec render(Macro.t(), keyword()) :: String.t()
  def render(node, opts \\ []) do
    Sourceror.to_string(node, Keyword.put_new(opts, :locals_without_parens, []))
  end

  defp heex_regions([], _state, _start, acc), do: Enum.reverse(acc)
  defp heex_regions([{"<", i}, {"%", _} | rest], :markup, _, acc), do: heex_regions(rest, :eex, i + 2, acc)
  defp heex_regions([{"{", i} | rest], :markup, _, acc), do: heex_regions(rest, {:brace, 1}, i + 1, acc)

  defp heex_regions([{"%", i}, {">", _} | rest], :eex, s, acc),
    do: heex_regions(rest, :markup, nil, [{s, i} | acc])

  defp heex_regions([{"{", _} | rest], {:brace, d}, s, acc), do: heex_regions(rest, {:brace, d + 1}, s, acc)

  defp heex_regions([{"}", i} | rest], {:brace, 1}, s, acc),
    do: heex_regions(rest, :markup, nil, [{s, i} | acc])

  defp heex_regions([{"}", _} | rest], {:brace, d}, s, acc), do: heex_regions(rest, {:brace, d - 1}, s, acc)
  defp heex_regions([_ | rest], state, s, acc), do: heex_regions(rest, state, s, acc)

  defp earliest_start(%{start: [line: line, column: col]} = range, node) do
    {_node, {line, col}} =
      Macro.prewalk(node, {line, col}, fn
        {_, meta, _} = inner, earliest when is_list(meta) ->
          here = {meta[:line], meta[:column]}

          if is_integer(elem(here, 0)) and is_integer(elem(here, 1)) and here < earliest,
            do: {inner, here},
            else: {inner, earliest}

        inner, earliest ->
          {inner, earliest}
      end)

    %{range | start: [line: line, column: col]}
  end

  # A literal before `end` (`fn -> nil end`) ends one past itself in Sourceror, on the space: a patch
  # over it ate the space, `nilend`. No node ends on whitespace.
  defp off_blanks(c, line) when c > 1 do
    if String.at(line, c - 2) in [" ", "\t"], do: off_blanks(c - 1, line), else: c
  end

  defp off_blanks(c, _line), do: c

  defp move_code({line, i}, content, shift, indent) do
    if i in content, do: line, else: move(line, shift, indent)
  end

  defp move(line, shift, indent) do
    if String.trim(line) == "", do: "", else: indent <> String.slice(line, shift..-1//1)
  end

  # The lines of `code` (1-based) inside a literal that spans several: after the line it opens on,
  # through the line it closes on. A `->` arm (a statement `stmt` reaches) parses only inside a
  # `fn`, which opens on the arm's own first line, so the numbers hold. Code that parses neither way
  # has none found, and moves whole.
  defp literal_lines(code) do
    parsed =
      with {:error, _} <- quoted(code),
           do: quoted("fn " <> code <> "\nend")

    case parsed do
      {:ok, ast} -> ast |> Macro.prewalker() |> Enum.flat_map(&inner_lines/1) |> MapSet.new()
      {:error, _} -> MapSet.new()
    end
  end

  defp inner_lines(node) do
    if literal?(node), do: lines_after_first(Sourceror.get_range(node)), else: []
  end

  defp lines_after_first(%{start: [line: a, column: _], end: [line: b, column: _]}) when b > a,
    do: Enum.to_list((a + 1)..b)

  defp lines_after_first(_range), do: []

  defp literal?({:__block__, meta, [value]}) when is_binary(value) or is_list(value),
    do: meta[:delimiter] != nil

  defp literal?({:<<>>, meta, _parts}), do: meta[:delimiter] != nil

  defp literal?({sigil, _meta, _args}) when is_atom(sigil),
    do: String.starts_with?(Atom.to_string(sigil), "sigil_")

  defp literal?(_node), do: false

  defp shared_indent(lines) do
    lines
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.map(&(String.length(&1) - String.length(String.trim_leading(&1))))
    |> Enum.min(fn -> 0 end)
  end

  # Sourceror ends an interpolated string with escaped quotes (`"n: \"#{x}\"} y"`) one column short
  # of its closing quote (a sigil or quoted atom with an escaped closer too), and every node that
  # ends in one inherits it: an insert after such a statement went INSIDE the literal, where it
  # still parsed. The true end is the literal's own closer, found by reading it from its opener.
  defp past_strings(range, node, source) do
    lines = String.split(source, "\n")
    now = {range.end[:line], range.end[:column]}

    ends =
      for literal <- node |> Macro.prewalker() |> Enum.to_list(),
          {opener, closer, interpolates?, modifiers} <- [opening(literal)],
          %{start: start} <- [Sourceror.get_range(literal)],
          {line, column} <- [string_end(lines, start, opener, closer, interpolates?)],
          do: {line, column + modifiers}

    case Enum.max(ends, fn -> nil end) do
      {line, column} = stop when stop > now -> %{range | end: [line: line, column: column]}
      _ -> range
    end
  end

  # What opens a literal Sourceror ends short, as `{opener text, closer, interpolates?, modifiers
  # after the closer}`: a quoted string, a quoted atom (`:"…"`) or a one-delimiter sigil, whose
  # closer is the delimiter's mate.
  defp opening({:<<>>, meta, _parts}),
    do: if(meta[:delimiter] == "\"", do: {"\"", "\"", true, 0})

  defp opening({:__block__, meta, [atom]}) when is_atom(atom),
    do: if(meta[:delimiter] == "\"", do: {":\"", "\"", true, 0})

  defp opening({{:., _, [:erlang, :binary_to_atom]}, _meta, _args}), do: {":\"", "\"", true, 0}

  defp opening({sigil, meta, [_string, modifiers]}) when is_atom(sigil) and is_list(modifiers) do
    with "sigil_" <> name <- Atom.to_string(sigil),
         <<delimiter::binary-size(1)>> <- meta[:delimiter] do
      {"~" <> name <> delimiter, Map.get(@mates, delimiter, delimiter), name == String.downcase(name),
       length(modifiers)}
    else
      _ -> nil
    end
  end

  defp opening(_node), do: nil

  # `{line, column}` just past the closing delimiter of the literal at `line:column`, which must
  # start with `opener`; honors `\` escapes and, in an interpolating literal, `#{…}` (a string
  # inside one is skipped whole); nil if unclosed or not the literal expected.
  # Read lazily, up to the closer: read to the end of the file, a node with many strings in
  # it cost the rest of the file once per string.
  defp string_end(lines, [line: line, column: column], opener, closer, interpolates?) do
    graphemes =
      lines
      |> Enum.drop(line - 1)
      |> Stream.with_index(line)
      |> Stream.flat_map(fn {text, no} ->
        text
        |> String.graphemes()
        |> Stream.with_index(1)
        |> Stream.map(fn {g, c} -> {g, no, c} end)
        |> Stream.concat([{"\n", no, String.length(text) + 1}])
      end)
      |> Stream.drop(column - 1)

    skip = String.length(opener)

    if Enum.map(Enum.take(graphemes, skip), &elem(&1, 0)) == String.graphemes(opener) do
      graphemes
      |> Stream.drop(skip)
      |> Enum.reduce_while({[0], nil}, &scan_string(&1, &2, {closer, interpolates?}))
      |> case do
        {:closed, stop} -> stop
        _unclosed -> nil
      end
    end
  end

  # The state is `{depths, pending}`: the interpolation depth of each string open, innermost first
  # (a `"` inside `#{…}` opens another), and whether the last grapheme was a `\` or a `#`.
  # Only the outermost literal ends at `closer` and only an interpolating one has `#{…}`; a string
  # inside an interpolation is always `"`.
  defp scan_string(_escaped, {depths, :escape}, _literal), do: {:cont, {depths, nil}}

  defp scan_string({"{", _, _}, {[0 | outer], :hash}, _literal), do: {:cont, {[1 | outer], nil}}
  defp scan_string(g, {depths, :hash}, literal), do: scan_string(g, {depths, nil}, literal)
  defp scan_string({"\\", _, _}, {depths, nil}, _literal), do: {:cont, {depths, :escape}}

  defp scan_string({closer, no, c}, {[0], nil}, {closer, _interpolates?}),
    do: {:halt, {:closed, {no, c + 1}}}

  defp scan_string({"\"", _, _}, {[0, next | outer], nil}, _literal), do: {:cont, {[next | outer], nil}}

  defp scan_string({"\"", _, _}, {[d | _] = depths, nil}, _literal) when d > 0,
    do: {:cont, {[0 | depths], nil}}

  defp scan_string({"#", _, _}, {[0 | _] = depths, nil}, {_closer, true}), do: {:cont, {depths, :hash}}

  defp scan_string({"{", _, _}, {[d | outer], nil}, _literal) when d > 0,
    do: {:cont, {[d + 1 | outer], nil}}

  defp scan_string({"}", _, _}, {[d | outer], nil}, _literal) when d > 0,
    do: {:cont, {[d - 1 | outer], nil}}

  defp scan_string(_g, state, _literal), do: {:cont, state}

  defp line(meta) when is_list(meta), do: Keyword.get(meta, :line, "?")
  defp line(_meta), do: "?"

  defp excerpt(content, line) when is_integer(line) do
    lines = String.split(content, "\n")

    for n <- max(line - 1, 1)..line//1, text = Enum.at(lines, n - 1), into: "" do
      "\n" <> String.pad_leading(Integer.to_string(n), 4) <> " | " <> text
    end
  end

  defp excerpt(_content, _line), do: ""

  defp parse_string(code) do
    Sourceror.parse_string(code)
  rescue
    FunctionClauseError -> Sourceror.parse_string(String.replace(code, ~r/(\s*\n[ \t]*#[^\n]*)+\s*\z/, ""))
  end

  defp grapheme_columns({:ok, ast}, code), do: {:ok, graphemes(ast, code, &parse_string/1)}
  defp grapheme_columns(error, _code), do: error

  defp first_codepoints(line) do
    line
    |> String.graphemes()
    |> Enum.map_join(fn grapheme ->
      [codepoint | _] = String.to_charlist(grapheme)
      <<codepoint::utf8>>
    end)
  end

  defp node_metas(ast) do
    {_, metas} =
      Macro.prewalk(ast, [], fn
        {_form, meta, _args} = node, acc when is_list(meta) -> {node, [meta | acc]}
        node, acc -> {node, acc}
      end)

    Enum.reverse(metas)
  end

  # Both ASTs read the same tokens, so their nodes pair up in walk order; any other shape is no pair.
  defp copy_metas(ast, metas) do
    {same, rest} =
      Macro.prewalk(ast, metas, fn
        {form, meta, args}, [next | rest] when is_list(meta) -> {{form, own_comments(next, meta), args}, rest}
        {_form, meta, _args} = node, [] when is_list(meta) -> {node, :short}
        node, rest -> {node, rest}
      end)

    if rest == [], do: {:ok, same}, else: :error
  end

  # The cut parse's comments have cut text (`# café ❤️` lost its marks): a reprint of the node wrote
  # it. Each comment keeps the cut parse's place and its own words.
  defp own_comments(cut, meta) do
    Enum.reduce([:leading_comments, :trailing_comments], cut, fn key, acc ->
      case {acc[key], meta[key]} do
        {[_ | _] = cuts, [_ | _] = own} when length(cuts) == length(own) ->
          Keyword.put(acc, key, Enum.zip_with(cuts, own, &%{&1 | text: &2.text}))

        _ ->
          acc
      end
    end)
  end

  defp patch_lf(source, patches),
    do: Sourceror.patch_string(source, Enum.map(patches, &Map.put(&1, :preserve_indentation, false)))

  # Lines before and after the patched span keep their own ending; lines inside it take the ending
  # of the line the span began on.
  defp restore_endings(source, lf, patched) do
    crs = source |> String.split("\n") |> Enum.map(&String.ends_with?(&1, "\r"))
    old = String.split(lf, "\n")
    new = String.split(patched, "\n")
    head = old |> Enum.zip(new) |> Enum.take_while(fn {a, b} -> a == b end) |> length()

    tail =
      old
      |> Enum.reverse()
      |> Enum.zip(Enum.reverse(new))
      |> Enum.take_while(fn {a, b} -> a == b end)
      |> length()
      |> min(min(length(old), length(new)) - head)

    last = length(new) - 1

    new
    |> Enum.with_index()
    |> Enum.map_join("\n", fn {line, i} ->
      cr =
        cond do
          i == last -> false
          i < head -> Enum.at(crs, i)
          i >= length(new) - tail -> Enum.at(crs, length(old) - (length(new) - i))
          true -> Enum.at(crs, min(head, length(crs) - 1))
        end

      if cr, do: line <> "\r", else: line
    end)
  end
end
