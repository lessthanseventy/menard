defmodule Menard.Hook.Report do
  @moduledoc """
  What the hook says of files a tool wrote: the formatter's changes, the compiler's and credo's
  findings, and the lint an earlier call left pending.
  """

  alias Menard.Hook.Project
  alias Menard.Hook.Session
  alias Menard.Run.Lint

  @moved "Edit against these lines as they are now, not as you last read them."

  @diff_lines 40

  # menard formatted what it wrote, so credo is all that is left to say of it
  @doc "The lint notes on `files` menard wrote itself, as an answer."
  @spec linted(map(), [term()]) :: Menard.Hook.answer()
  def linted(hook, files) do
    paths = for file <- files, is_binary(file), do: Path.expand(file, hook.root)

    notes =
      for {dir, written} <- Project.by_project(paths),
          note <- lint(hook, dir, Enum.map(written, &Path.relative_to(&1, dir))),
          do: note

    if notes == [], do: :quiet, else: {:context, Enum.join(notes, "\n") <> "\n"}
  end

  @doc "Formats and lints `files` and answers with what that found; `keep` picks the files of each project."
  @spec written([term()], map(), (list(), String.t() -> list())) :: Menard.Hook.answer()
  def written(files, hook, keep) do
    reports =
      for {dir, files} <- Project.by_project(files),
          files = keep.(files, dir),
          files != [],
          do: project_report(hook, dir, files)

    reports =
      reports ++
        for file <-
              files
              |> Enum.filter(&(is_binary(&1) and File.regular?(&1) and Menard.Lang.known?(&1)))
              |> then(&if(&1 == [], do: [], else: keep.(&1, hook.root))),
            do: lang_report(hook, file)

    answer(
      Enum.flat_map(reports, & &1.problems),
      Enum.flat_map(reports, & &1.changes),
      Enum.flat_map(reports, & &1.notes)
    )
  end

  # what an earlier call's lint found, with this answer (this call's own waits for the next)
  @doc "`answer` with what an earlier call's lint found added."
  @spec with_pending(Menard.Hook.answer(), map()) :: Menard.Hook.answer()
  def with_pending(answer, %{event: "PostToolUse"} = hook) do
    files =
      hook.state
      |> Path.join("menard-pending-#{hook.session}-*")
      |> Path.wildcard()
      |> Enum.reject(&String.ends_with?(&1, "-#{hook.call}"))

    notes = Enum.map(files, &File.read!/1)
    Enum.each(files, &File.rm/1)

    case {notes, answer} do
      {[], _} -> answer
      {_, :quiet} -> {:context, Enum.join(notes, "\n")}
      {_, {kind, text}} -> {kind, Enum.join(notes, "\n") <> "\n" <> text}
    end
  end

  def with_pending(answer, _hook), do: answer

  # credo on what this session changed in the files, when the project lints with it: found at write
  # time it is one edit; found in CI it is a round trip. Its default level; --strict is the project's.
  defp credo(_hook, _dir, []), do: []

  defp credo(hook, dir, rels) do
    case Lint.credo_changed(dir, rels, hook.run) do
      [] -> []
      found -> ["credo, on lines you changed:\n" <> Enum.map_join(found, "\n", &"  #{&1[:at]} #{&1.message}")]
    end
  end

  # The compile arm: the compiler's warnings in the files this call wrote. 42 red gates in the
  # operator's sessions were warnings-as-errors, found only when the gate ran; an incremental
  # compile is under a second.
  defp compiler(%{compile: false}, _dir, _files), do: []

  defp compiler(hook, dir, files) do
    mine = MapSet.new(files, &Path.relative_to(&1, dir))

    found =
      for %{kind: kind, at: at, message: message} <- hook.run.(dir, "compile", [])[:failures] || [],
          kind in ["warning", "error"],
          is_binary(at),
          at |> String.split(":") |> hd() |> then(&(&1 in mine)),
          do: "  #{at} #{message |> String.split("\n") |> hd()}"

    if found == [], do: [], else: ["the compiler, on files you changed:\n" <> Enum.join(found, "\n")]
  end

  defp diff(before, now) do
    lines =
      Enum.flat_map(Menard.Diff.hunks(before, now), fn %{start: start, removed: removed, added: added} ->
        ["@@ line #{start} @@"] ++ Enum.map(removed, &("-" <> &1)) ++ Enum.map(added, &("+" <> &1))
      end)

    case Enum.split(lines, @diff_lines) do
      {lines, []} -> Enum.join(lines, "\n")
      {lines, more} -> Enum.join(lines, "\n") <> "\n… #{length(more)} more lines of the diff"
    end
  end

  # what the project's own `mix format` takes: a file its .formatter.exs inputs leave out (another
  # project's code kept as a fixture, under eval/) is not the project's to format. No .formatter.exs
  # to go by: all of them
  defp in_inputs(files, dir) do
    if File.regular?(Path.join(dir, ".formatter.exs")) do
      with {:ok, inputs} <- Menard.Run.read_formatter_inputs(dir) do
        inputs = MapSet.new(inputs, &Path.expand/1)
        {:ok, Enum.filter(files, &MapSet.member?(inputs, Path.expand(&1)))}
      end
    else
      {:ok, files}
    end
  end

  # a problem carries what was reformatted in the same call with it, or the next Edit on those files
  # is written against a stale read
  defp answer([], [], []), do: :quiet
  defp answer([], changes, notes), do: {:context, text(changes ++ notes, changes)}
  defp answer(problems, changes, notes), do: {:problem, text(problems ++ changes ++ notes, changes)}

  defp text(parts, changes) do
    body = Enum.map_join(parts, &(&1 <> "\n"))
    if changes == [], do: body, else: body <> @moved
  end

  defp project_report(hook, dir, files) do
    case in_inputs(files, dir) do
      {:ok, []} ->
        %{problems: [], changes: [], notes: []}

      {:ok, files} ->
        report(hook, dir, files)

      {:error, why} ->
        problems =
          for f <- files,
              do:
                "#{Path.relative_to(f, dir)} was written but its project's .formatter.exs does not evaluate (#{why})"

        %{problems: problems, changes: [], notes: []}
    end
  end

  defp report(hook, dir, files) do
    before = Map.new(files, &{&1, File.read!(&1)})
    reply = hook.run.(dir, "format", files)
    failed = Map.new(reply[:failures] || [], &{&1.at, &1.message})
    rel = &Path.relative_to(&1, dir)

    problems = for f <- files, why = failed[rel.(f)], do: "#{rel.(f)} was written but #{why}"
    formatted = Enum.reject(files, &failed[rel.(&1)])

    changes =
      for f <- formatted,
          diff = diff(before[f], File.read!(f)),
          diff != "",
          do: "#{rel.(f)} was reformatted:\n#{diff}"

    rels = Enum.map(formatted, rel)
    %{problems: problems, changes: changes, notes: lint(hook, dir, rels) ++ compiler(hook, dir, files)}
  end

  # what a write tool wrote in a language `Menard.Lang` has a row for: the write is done, so a file
  # that does not parse is named, not refused
  defp lang_report(hook, file) do
    code = File.read!(file)
    rel = Path.relative_to(file, hook.root)

    case Menard.Lang.parse(file, code) do
      {:error, why} ->
        %{problems: ["#{rel} was written but #{why}"], changes: [], notes: []}

      :ok ->
        formatted = Menard.Lang.format(file, code)
        if formatted != code, do: :ok = Menard.write_file(file, formatted)
        changes = if formatted != code, do: ["#{rel} was reformatted:\n#{diff(code, formatted)}"], else: []
        %{problems: [], changes: changes, notes: lang_lint(file, hook.root) ++ lang_missing(hook, file)}
    end
  end

  defp lang_lint(file, root) do
    case Menard.Lang.lint(file) do
      [] ->
        []

      found ->
        lines = Enum.map_join(found, "\n", &"  #{Path.relative_to(&1.at, root)} #{&1.kind}: #{&1.message}")
        ["lint, on lines you changed:\n#{lines}"]
    end
  end

  # a tool not installed is skipped, and a clean run would read as a clean file: said once a session
  defp lang_missing(hook, file) do
    new =
      for tool <- Menard.Lang.missing(file),
          mark = Session.session_file(hook, "lang-missing-#{tool}"),
          not File.exists?(mark) do
        File.write!(mark, "")
        tool
      end

    if new == [], do: [], else: ["not installed, so skipped on this write: #{Enum.join(new, ", ")}"]
  end

  # credo off the call's path: 2 s of CPU and up to 10 s of wall under load, paid at every write.
  # Under the hooks server its notes come with the session's next
  # PostToolUse answer (`with_pending/2`); at the CLI door, where no process outlives the call, now
  defp lint(%{async: true} = hook, dir, rels) do
    # a call in flight, so a take-up's purge waits for it rather than kill it
    Task.start(fn -> Menard.Calls.run(fn -> park_credo(hook, dir, rels) end) end)

    []
  end

  defp lint(hook, dir, rels), do: credo(hook, dir, rels)

  defp park_credo(hook, dir, rels) do
    case credo(hook, dir, rels) do
      [] -> :ok
      notes -> File.write!(Session.pending_path(hook), Enum.join(notes, "\n"))
    end
  end
end
