defmodule Menard.Run.FlakeLint do
  @moduledoc """
  A test's usual causes of flakes, read from its source before it runs: sleeps, wall-clock
  equality, shared state under `async: true`, fixed ports and paths, unordered collections taken
  as ordered, unbounded waits, a tmux call off the test's own server. Elixir tests, zig tests and
  zsh/sh e2e scripts. A line is waived by `# flake-ok: WHY` (`// flake-ok: WHY` in zig) on it or
  the line above; a waiver with no why is a finding.
  """

  alias Menard.Run.Lint

  @waiver ~r/(?:#|\/\/)\s*flake-ok\b(?::\s*(\S.*))?/

  @elixir [
    {~r/(?:Process\.|:timer\.)sleep\(/, "sleeps in a test",
     "wait on the event: assert_receive, or poll with a bound"},
    {~r/\b(?:DateTime|NaiveDateTime)\.utc_now\b|System\.(?:os_time|system_time)\b/,
     "reads the wall clock and compares it", "inject the time, or assert a range", :equality},
    {~r/\b(?:File\.ls!?|Map\.(?:keys|values|to_list)|MapSet\.to_list)\(/,
     "takes an unordered collection's order", "sort it, or compare as a set", :unsorted},
    {~r/\bport:\s*\d{2,5}\b|:gen_tcp\.listen\(\s*\d{2,5}\b|\.listen\(\s*\d{2,5}\b/, "uses a fixed port",
     "listen on port 0 and read the port back"},
    {~r/["']\/tmp\//, "uses a fixed path in /tmp",
     "use @tag :tmp_dir or System.tmp_dir!/0 with a unique name"},
    {~r/\bApplication\.put_env\(|\bSystem\.put_env\(|\bProcess\.register\(|\bname:\s*(?::|[A-Z])/,
     "shares global state in a test module that runs async",
     "run the module with async: false, or pass the state in", :async}
  ]

  @zig [
    {~r/\b(?:std\.(?:Thread|time)\.sleep|nanosleep)\(/, "sleeps in a test",
     "wait on the condition with a bound"},
    {~r/"\/tmp\//, "uses a fixed path in /tmp", "use std.testing.tmpDir"}
  ]

  @zsh [
    {~r/^\s*sleep\s+\d/, "sleeps a fixed time", "poll for the state with a bounded wait helper"},
    {~r/(?:^|[;&|(]\s*)tmux\s/, "calls tmux without the test's own -L server",
     "start it with tmux -L NAME and carry -L on every call", :tmux},
    {~r/\/tmp\//, "uses a fixed path in /tmp", "use a mktemp -d the test removes"},
    {~r/^\s*(?:until|while)\b.*(?:capture-pane|screen)/, "waits on screen text with no bound",
     "bound it: count tries or compare against $SECONDS", :unbounded}
  ]

  @doc "The flake findings in every test file of the repo at `dir`, on the lines changed since the last commit."
  @spec changed(String.t()) :: [map()]
  def changed(dir) do
    dir |> scan() |> Lint.only_changed(dir)
  end

  @doc "The flake findings in every test file under `dir`, old lines too."
  @spec scan(String.t()) :: [map()]
  def scan(dir) do
    dir
    |> test_files()
    |> Enum.flat_map(fn rel ->
      # only files a rule could apply to are read: the path decides first
      case File.read(Path.join(dir, rel)) do
        {:ok, source} -> lint(rel, source)
        _ -> []
      end
    end)
  end

  @doc "The findings in one file's `source`, by the kind of file `rel` is."
  @spec lint(String.t(), String.t()) :: [map()]
  def lint(rel, source) do
    case rules(rel, source) do
      nil -> []
      {rules, comment} -> lint_lines(rel, String.split(source, "\n"), rules, comment)
    end
  end

  defp lint_lines(rel, lines, rules, comment) do
    async? = Enum.any?(lines, &(&1 =~ ~r/async:\s*true/))
    prev = [nil | lines]

    # zig keeps tests beside the code: its rules apply inside `test "…" {` blocks only
    scoped =
      if String.ends_with?(rel, ".zig"),
        do: zig_test_lines(lines),
        else: Enum.map(lines, fn _ -> true end)

    found =
      for {{{line, before}, in_scope?}, n} <- Enum.with_index(Enum.zip(Enum.zip(lines, prev), scoped), 1),
          in_scope?,
          finding <- findings(line, before, rules, comment, async?),
          do: %{kind: "flake", at: "#{rel}:#{n}", message: finding}

    found ++ async_flip(rel, lines, prev, rules, comment, async?)
  end

  # Turning a module async changes that one line and leaves its shared-state lines old, which only
  # a changed-lines filter would drop: the finding goes on the async line too, naming the first
  defp async_flip(_rel, _lines, _prev, _rules, _comment, false), do: []

  defp async_flip(rel, lines, prev, rules, comment, true) do
    entries = Enum.with_index(Enum.zip(lines, prev), 1)

    shared =
      Enum.find(entries, fn {{line, before}, _} ->
        findings(line, before, rules, comment, true) != [] and hits_async?(line, rules)
      end)

    async = Enum.find(entries, fn {{line, _}, _} -> line =~ ~r/async:\s*true/ end)

    with {{_, _}, at} <- shared,
         {{line, before}, n} <- async,
         :none <- waived(line, before) do
      [
        %{
          kind: "flake",
          at: "#{rel}:#{n}",
          message:
            "async: true over shared state at line #{at}: run the module with async: false, or pass the state in (Flake)"
        }
      ]
    else
      _ -> []
    end
  end

  defp hits_async?(line, rules),
    do:
      Enum.any?(rules, fn rule ->
        tuple_size(rule) == 4 and elem(rule, 3) == :async and line =~ elem(rule, 0)
      end)

  defp zig_test_lines(lines) do
    lines
    |> Enum.scan(false, fn line, inside ->
      cond do
        line =~ ~r/^test\b/ -> true
        line =~ ~r/^\}/ -> false
        true -> inside
      end
    end)
  end

  defp findings(line, before, rules, comment, async?) do
    case waived(line, before) do
      {:waived, why} when why not in [nil, ""] ->
        []

      {:waived, _} ->
        ["a flake waiver with no why: write `flake-ok: WHY` (Flake)"]

      :none ->
        if String.starts_with?(String.trim_leading(line), comment), do: [], else: hits(line, rules, async?)
    end
  end

  # The line above waives this one only when it is a comment of its own and gives a why: a bare
  # waiver there is a finding on its own line, and the line below is judged as if it were not there
  defp waived(line, before) do
    above = before && String.match?(before, ~r/^\s*(?:#|\/\/)/) && Regex.run(@waiver, before)

    case Regex.run(@waiver, line) || (match?([_, _], above) && above) do
      [_, why] -> {:waived, why}
      [_] -> {:waived, nil}
      _ -> :none
    end
  end

  defp hits(line, rules, async?) do
    for rule <- rules,
        hit?(rule, line, async?),
        do: "#{elem(rule, 1)}: #{elem(rule, 2)} (Flake) `#{String.trim(line)}`"
  end

  defp hit?({re, _, _}, line, _), do: line =~ re
  defp hit?({re, _, _, :equality}, line, _), do: line =~ re and line =~ ~r/==|assert_equal/
  defp hit?({re, _, _, :unsorted}, line, _), do: line =~ re and not (line =~ "sort")
  defp hit?({re, _, _, :async}, line, async?), do: async? and line =~ re
  defp hit?({re, _, _, :tmux}, line, _), do: line =~ re and not (line =~ ~r/\s-[LS]\s/)

  defp hit?({re, _, _, :unbounded}, line, _),
    do: line =~ re and not (line =~ ~r/timeout|SECONDS|-lt|-le|tries/)

  defp rules(rel, source) do
    case kind(rel) do
      :elixir -> {@elixir, "#"}
      :zig -> if source =~ ~s(test "), do: {@zig, "//"}
      :zsh -> {@zsh, "#"}
      nil -> nil
    end
  end

  defp kind(rel) do
    cond do
      String.ends_with?(rel, "_test.exs") -> :elixir
      String.ends_with?(rel, ".zig") -> :zig
      Path.extname(rel) in [".zsh", ".sh"] and rel =~ ~r/(^|\/)(test|tests|e2e)(\/|$)/ -> :zsh
      true -> nil
    end
  end

  defp test_files(dir) do
    case System.cmd(
           "git",
           ["-C", dir, "-c", "core.quotePath=false", "ls-files", "-z", "-co", "--exclude-standard"],
           stderr_to_stdout: true
         ) do
      {out, 0} ->
        out
        |> String.split(<<0>>, trim: true)
        |> Enum.reject(&String.starts_with?(&1, "test/fixtures/"))
        |> Enum.filter(&kind/1)

      _ ->
        []
    end
  end
end
