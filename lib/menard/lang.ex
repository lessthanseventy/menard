defmodule Menard.Lang do
  @moduledoc """
  What a write does for a language that is not Elixir, one row per extension, or per shebang where a
  script has none: a parse check that refuses, a formatter, linters on the lines changed. A tool
  that is not installed is skipped, and `missing/2` says which.

  The formatter leaves alone a file not in its style at HEAD: one line's edit must not rewrite a
  whole file of someone else's style.
  """

  alias Menard.Run.Lint

  # a hung tool stalls the write that waits on it; `timeout` ends it with status 124. With none
  # (macOS without coreutils) the tool runs unbounded rather than failing as not found
  @tool_seconds 20

  # shellcheck on the file, not its stdin, so `-x` follows what it sources beside it (lib.sh of the
  # hooks): the sourced file's variables are assigned, and SC1091 "not following" is not said
  @shell %{
    parse: ~w(bash -n),
    format: ~w(shfmt --filename FILE),
    lint: [~w(shellcheck -f json -x -P SCRIPTDIR FILE)]
  }

  # `syntax` is what a refusal must say for the write to be refused: a tool that fails any other way
  # (biome on a biome.json it cannot read, rustfmt on a bad edition) says nothing of the file. The
  # rows without one are bash's and zsh's, whose `-n` fails only on syntax.
  @biome %{
    parse: ~w(biome format --colors=off --stdin-file-path FILE),
    syntax: ~r/ parse ━/u,
    config: ~w(biome.json biome.jsonc),
    format: ~w(biome format --colors=off --stdin-file-path FILE),
    lint: [~w(biome lint --colors=off --reporter=json FILE)]
  }

  # An HTML file's check is its inline scripts', each parsed as the JS file it would be (`parse/2`).
  @html %{@biome | format: [], lint: []}

  # -f: no startup file is read to check another's syntax; the file by name, for its line numbers
  @zsh %{parse: ~w(zsh -f -n /dev/stdin), format: [], lint: []}

  # a ruff.toml ruff cannot read fails the same way and says nothing of the file: `syntax`, as
  # biome's. A new file is formatted only under a ruff.toml: a pyproject.toml does not say ruff
  @ruff %{
    parse: ~w(ruff format --stdin-filename FILE -),
    syntax: ~r/^error: Failed to parse .*:\d+:\d+: /m,
    config: ~w(ruff.toml .ruff.toml),
    format: ~w(ruff format --stdin-filename FILE -),
    lint: [~w(ruff check --output-format json FILE)]
  }

  # rustfmt alone reads no Cargo.toml and takes 2015, where an `async fn` does not parse: the
  # newest edition parses nearly all the older ones hold, and a file its style would change is not
  # in that style at HEAD, so is left alone
  @rust %{
    parse: ~w(rustfmt --edition 2024),
    syntax: ~r/^ *--> <stdin>:\d+:\d+/m,
    format: ~w(rustfmt --edition 2024),
    lint: []
  }

  @yaml %{
    parse: ~w(yamlfmt -in),
    syntax: ~r/^yaml: /m,
    config: ~w(.yamlfmt .yamlfmt.yaml .yamlfmt.yml yamlfmt.yaml yamlfmt.yml),
    format: ~w(yamlfmt -in),
    lint: []
  }

  @tools %{
    ".yaml" => @yaml,
    ".yml" => @yaml,
    ".cs" => %{
      parse: ~w(csharpier format --stdin-path FILE),
      syntax: ~r/syntax errors/,
      config: ~w(.csharpierrc .csharpierrc.json .csharpierrc.yaml),
      format: ~w(csharpier format --stdin-path FILE),
      lint: []
    },
    ".py" => @ruff,
    ".pyi" => @ruff,
    ".go" => %{
      parse: ~w(gofmt),
      syntax: ~r/^<standard input>:\d+:\d+: /m,
      format: ~w(gofmt),
      lint: []
    },
    ".rs" => @rust,
    ".gd" => %{
      parse: ~w(gdparse -),
      syntax: ~r/at line \d+, column \d+/,
      format: ~w(gdformat -),
      lint: [~w(gdlint FILE)]
    },
    ".toml" => %{
      parse: ~w(taplo fmt -),
      syntax: ~r/^error: invalid TOML/m,
      format: ~w(taplo fmt -),
      lint: []
    },
    ".zsh" => @zsh,
    # biome knows the files whose JSON may hold comments (tsconfig.json) by their names
    ".json" => @biome,
    ".jsonc" => @biome,
    ".nix" => %{
      parse: ~w(nix-instantiate --parse -),
      syntax: ~r/^error: /m,
      format: ~w(nixfmt -),
      lint: [~w(statix check -s -o json), ~w(nil diagnostics -- -)]
    },
    ".lua" => %{
      parse: ~w(luac -p -),
      syntax: ~r/^luac: \S+:\d+: /m,
      format: ~w(stylua -),
      lint: []
    },
    # ast-check refuses an unused local, which is a change half made, so it is the linter and
    # zig fmt, which refuses only bad syntax, is the parse check
    ".zig" => %{
      parse: ~w(zig fmt --stdin),
      syntax: ~r/^<stdin>:\d+:\d+: error: /m,
      format: ~w(zig fmt --stdin),
      lint: [~w(zig ast-check --color off)]
    },
    ".ts" => @biome,
    ".tsx" => @biome,
    ".mts" => @biome,
    ".cts" => @biome,
    ".html" => @html,
    ".htm" => @html,
    ".js" => @biome,
    ".jsx" => @biome,
    ".mjs" => @biome,
    ".cjs" => @biome,
    ".sh" => @shell,
    ".bash" => @shell
  }

  @doc "The extensions with a row."
  @spec extensions() :: [String.t()]
  def extensions, do: Map.keys(@tools)

  @doc """
  Whether `file` has a row, going by `code` where its name does not say, or by what is on disk.
  """
  @spec known?(String.t(), String.t() | nil) :: boolean()
  def known?(file, code \\ nil), do: row(file, code) != nil

  @doc "`file`'s tools that are not installed, each skipped."
  @spec missing(String.t(), String.t() | nil) :: [String.t()]
  def missing(file, code \\ nil) do
    case row(file, code) do
      nil ->
        []

      row ->
        for [exe | _] <- [row.parse, row.format | row.lint], !System.find_executable(exe), uniq: true, do: exe
    end
  end

  @doc "`:ok`, or why `code` is not written to `file`: it does not parse."
  @spec parse(String.t(), String.t()) :: :ok | {:error, String.t()}
  def parse(file, code) do
    if Path.extname(file) in [".html", ".htm"],
      do: parse_scripts(file, code),
      else: parse_code(file, code)
  end

  @doc "`code` through `file`'s formatter, or as it is: the file is not in its style at HEAD."
  @spec format(String.t(), String.t()) :: String.t()
  def format(file, code) do
    with %{format: [exe | _] = argv} = row <- row(file, code),
         true <- System.find_executable(exe) != nil,
         true <- in_style?(row, file),
         {out, 0} <- tool(argv, file, code) do
      out
    else
      _ -> code
    end
  end

  @doc """
  What `file`'s linters find on it as it is on disk, on the lines changed since the last commit:
  `kind`, `message`, `at`, as a run verb's failures.
  """
  @spec lint(String.t()) :: [map()]
  def lint(file) do
    code = File.read!(file)
    base = Path.basename(file)

    row = row(file, code) || %{lint: []}

    ran =
      for [exe | _] = argv <- unconfigured_lint(row, file),
          {out, status} <- List.wrap(tool(argv, file, code, lint_redirect(exe))),
          do: {exe, issues(exe, out, base), crashed?(exe, out, status)}

    dir = Path.dirname(file)
    found = Enum.flat_map(ran, &elem(&1, 1))

    found =
      if found == [],
        do: [],
        else: Enum.map(Lint.only_changed(found, dir), &%{&1 | at: Path.join(dir, &1.at)})

    # a linter that did not report is no clean file: said, with no line, as it is the file's
    found ++
      for {exe, _, true} <- ran,
          do: %{kind: exe, message: "#{exe} did not report, so this file was not linted", at: file}
  end

  # a clean run says nothing (statix) or an empty report; anything else that is no report, or a stop
  # at the deadline, is a tool that did not get to say
  defp crashed?(_exe, _out, 124), do: true
  defp crashed?(_exe, "", 0), do: false

  defp crashed?(exe, out, _status) when exe in ~w(ruff shellcheck),
    do: not match?({:ok, found} when is_list(found), JSON.decode(out))

  defp crashed?("biome", out, _status), do: not match?({:ok, %{"diagnostics" => _}}, JSON.decode(out))
  defp crashed?("statix", out, _status), do: not match?({:ok, %{"report" => _}}, JSON.decode(out))
  defp crashed?(exe, out, status) when exe in ~w(zig gdlint), do: status != 0 and issues(exe, out, "") == []
  defp crashed?(_exe, _out, _status), do: false

  # biome's a11y group is for HTML: on GTK or terminal JSX its findings cannot be satisfied. Where
  # the repo has no biome config to say otherwise, they are left out
  defp unconfigured_lint(%{lint: [["biome" | _] = argv]} = row, file) do
    if configured?(row, Path.dirname(file), "/"), do: [argv], else: [argv ++ ["--skip=a11y"]]
  end

  defp unconfigured_lint(row, _file), do: row.lint

  # a script says what it is in its first line: a `.sh` of zsh's does not parse under bash, and is
  # zsh's; one with no extension has a row only by this
  defp row(file, code) do
    case {Path.extname(file), shebang(file, code)} do
      {extension, "zsh"} when extension in ["", ".sh", ".bash"] -> @zsh
      {".sh", other} when other in ~w(fish ksh) -> nil
      {".bash", other} when other in ~w(fish ksh) -> nil
      {"", shell} when shell in ~w(bash sh dash) -> @shell
      {extension, _shell} -> @tools[extension]
    end
  end

  # only where the name leaves it open: an Elixir file goes through here on every write
  defp shebang(file, code) do
    with true <- Path.extname(file) in ["", ".sh", ".bash"],
         code when is_binary(code) <- code || read(file),
         [_, shell] <-
           Regex.run(~r/\A#!\s*(?:\S*\/)?(?:env\s+(?:-\S+\s+)*)?(bash|dash|zsh|fish|ksh|sh)(?:\s|$)/, code) do
      shell
    else
      _ -> nil
    end
  end

  defp read(file) do
    case File.read(file) do
      {:ok, code} -> code
      _ -> nil
    end
  end

  defp in_style?(row, file) do
    dir = Path.dirname(file)

    case System.cmd("git", ["-C", dir, "rev-parse", "--show-toplevel"], stderr_to_stdout: true) do
      {top, 0} ->
        case System.cmd("git", ["-C", dir, "show", "HEAD:./#{Path.basename(file)}"], stderr_to_stdout: true) do
          {was, 0} -> tool(row.format, file, was) == {was, 0}
          # not at HEAD: new, and no one's style yet
          _new -> configured?(row, dir, String.trim(top))
        end

      # no history to say whose style it is
      _outside ->
        false
    end
  end

  # ast-check says its errors on stderr only
  defp lint_redirect("zig"), do: "2>&1"
  defp lint_redirect("gdlint"), do: "2>&1"
  defp lint_redirect(_exe), do: "2>/dev/null"

  # a formatter whose defaults are no house style (biome's) takes a new file only where the repo
  # configures it, between the file and the repo's top
  defp configured?(%{config: names}, dir, top) do
    dir
    |> Path.expand()
    |> Stream.unfold(fn
      nil -> nil
      d -> {d, if(Path.dirname(d) == d, do: nil, else: Path.dirname(d))}
    end)
    |> Enum.take_while(&String.starts_with?(&1, top))
    |> Enum.any?(fn d -> Enum.any?(names, &File.exists?(Path.join(d, &1))) end)
  end

  defp configured?(_row, _dir, _top), do: true

  defp issues("zig", out, base) do
    for [_, line, message] <- Regex.scan(~r/^<stdin>:(\d+):\d+: error: (.+)$/m, out),
        do: %{kind: "zig", message: message, at: "#{base}:#{line}"}
  end

  defp issues("gdlint", out, base) do
    for [_, line, message] <- Regex.scan(~r/^.+:(\d+): Error: (.+)$/m, out),
        do: %{kind: "gdlint", message: message, at: "#{base}:#{line}"}
  end

  defp issues("ruff", out, base) do
    case JSON.decode(out) do
      {:ok, found} when is_list(found) ->
        for %{"code" => code, "message" => message, "filename" => file, "location" => %{"row" => line}} <-
              found,
            Path.basename(file) == base,
            do: %{kind: "ruff", message: "#{code}: #{message}", at: "#{base}:#{line}"}

      _ ->
        []
    end
  end

  defp issues("biome", out, base) do
    case JSON.decode(out) do
      {:ok, %{"diagnostics" => found}} ->
        for %{"category" => "lint/" <> rule, "message" => message, "location" => location} <- found,
            %{"path" => path, "start" => %{"line" => line}} = location,
            Path.basename(path) == base,
            do: %{kind: "biome", message: "#{Path.basename(rule)}: #{message}", at: "#{base}:#{line}"}

      _ ->
        []
    end
  end

  defp issues("shellcheck", out, base) do
    case JSON.decode(out) do
      {:ok, found} when is_list(found) ->
        # a followed file's findings are its own, not this file's at the same line numbers
        for %{"file" => file, "line" => line, "code" => code, "message" => message} <- found,
            Path.basename(file) == base,
            do: %{kind: "shellcheck", message: "SC#{code}: #{message}", at: "#{base}:#{line}"}

      _ ->
        []
    end
  end

  defp issues("statix", out, base) do
    case JSON.decode(out) do
      {:ok, %{"report" => report}} ->
        for %{"diagnostics" => diagnostics} <- report,
            %{"at" => %{"from" => %{"line" => line}}, "message" => message} <- diagnostics,
            do: %{kind: "statix", message: message, at: "#{base}:#{line}"}

      _ ->
        []
    end
  end

  # What is unused, which neither the parse check nor statix says: nil's errors are what the parse
  # check has refused already, and its other warnings statix's. Its output is for humans, with no
  # other format: a line it no longer matches is a finding unsaid, not a crash.
  defp issues("nil", out, base) do
    plain = String.replace(out, ~r/\e\[[0-9;]*m/, "")

    for [_, message, line] <- Regex.scan(~r/warning\[unused_\w+\]: (.+)\n\s*┌─ -:(\d+):/u, plain),
        do: %{kind: "nil", message: message, at: "#{base}:#{line}"}
  end

  # `code` on the tool's stdin, as the file it will be; nil where the tool is not installed. Beside
  # the file, for the config it reads from there (.editorconfig, statix.toml, stylua.toml).
  defp tool([exe | _] = argv, file, code, redirect \\ "2>/dev/null") do
    if System.find_executable(exe) do
      input =
        Path.join(System.tmp_dir!(), "menard-lang-#{System.pid()}-#{System.unique_integer([:positive])}")

      argv = Enum.map(argv, &if(&1 == "FILE", do: Path.expand(file), else: &1))
      limit = if System.find_executable("timeout"), do: "timeout #{@tool_seconds} ", else: ""
      dir = Path.dirname(Path.expand(file))
      cd = if File.dir?(dir), do: dir, else: System.tmp_dir!()
      File.write!(input, code)

      try do
        System.cmd("sh", ["-c", ~s(exec #{limit}"$@" <"$0" #{redirect}), input | argv], cd: cd)
      after
        File.rm(input)
      end
    end
  end

  # A Claude Code workflow script is no module: after `export const meta = …` it runs as the body
  # of an async function, where a top-level `return` and `await` are how it ends. It is parsed as
  # that body, on the same lines.
  defp parsed_as(file, code) do
    if Path.extname(file) == ".js" and code =~ ~r/\A(?:\s|\/\/[^\n]*\n|\/\*.*?\*\/)*export const meta\s*=/s,
      do:
        "async function workflow() {" <>
          String.replace(code, "export const meta", "const meta", global: false) <> "\n}\n",
      else: code
  end

  # Each script on its own, as its own file, under the lines it has in the HTML: biome's line
  # numbers are then the HTML file's. A script with a `src`, or a type that is no JavaScript (JSON,
  # a template), is not parsed.
  defp parse_scripts(file, html) do
    virtual = Path.rootname(file) <> ".html"

    Enum.find_value(inline_scripts(html), :ok, fn {line, kind, script} ->
      ext = if kind == :module, do: ".js", else: ".cjs"

      case parse_code(virtual <> ext, String.duplicate("\n", line - 1) <> script) do
        :ok -> nil
        {:error, why} -> {:error, String.replace(why, virtual <> ext, file)}
      end
    end)
  end

  # A body with a template's markers (`{{`, `{%`, `<%`) is not JavaScript until its server has
  # filled it in, so it is skipped.
  defp inline_scripts(html) do
    for [{start, _}, {attrs_at, attrs_len}, {body_at, body_len}] <-
          Regex.scan(~r/<script\b([^>]*)>(.*?)<\/script\s*>/is, html, return: :index),
        kind = script_kind(binary_part(html, attrs_at, attrs_len)),
        kind != nil,
        body = binary_part(html, body_at, body_len),
        not (body =~ ~r/\{\{|\{%|<%/),
        do: {line_at(html, start) + count_newlines(html, start, body_at - start), kind, uncomment(kind, body)}
  end

  # a classic script runs sloppy, a module strict: `:classic` is parsed as script, `:module` as module.
  # A script with a `src`, or of another type, is no inline JavaScript.
  defp script_kind(attrs) do
    if attrs =~ ~r/\ssrc\s*=/i do
      nil
    else
      case Regex.run(~r/\stype\s*=\s*["']?([^\s"'>]*)/i, attrs) do
        nil -> :classic
        [_, type] -> script_kind_of_type(String.downcase(type))
      end
    end
  end

  # the `<!--` … `-->` wrapper of old pages is a line comment to a classic script, which biome has no
  # parser for; a module has none
  defp uncomment(:classic, body), do: String.replace(body, ~r/^(\s*)(?:<!--|-->)/m, "\\1//")
  defp uncomment(:module, body), do: body

  defp script_kind_of_type("module"), do: :module
  defp script_kind_of_type(type) when type in ["", "text/javascript", "application/javascript"], do: :classic
  defp script_kind_of_type(_type), do: nil

  defp line_at(html, offset), do: 1 + count_newlines(html, 0, offset)

  defp count_newlines(html, from, len),
    do: html |> binary_part(from, len) |> :binary.matches("\n") |> length()

  defp parse_code(file, code) do
    with %{parse: argv} = row <- row(file, code),
         {out, status} when status != 0 <- tool(argv, file, parsed_as(file, code), ~s(2>&1 >/dev/null)),
         true <- out =~ Map.get(row, :syntax, ~r//) do
      {:error, "not parseable: #{out |> first_error() |> String.trim()}"}
    else
      _ -> :ok
    end
  end

  # biome reports every token after the first error as one more `FILE:L:C parse ━━━` diagnostic,
  # each with its frames: the first is the cause, the rest are counted. A header's path may hold a
  # space; a frame line starts with one, so it is never taken for a header
  defp first_error(out) do
    case Regex.split(~r/^(?=\S.*:\d+:\d+ parse )/m, out, trim: true) do
      [first, _ | _] = all ->
        n = length(all) - 1

        String.trim_trailing(first) <>
          "\n\nand #{n} more parse error#{if n > 1, do: "s"} from this file, not shown"

      _ ->
        out
    end
  end
end
