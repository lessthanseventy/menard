defmodule Menard do
  @moduledoc """
  Menard — Pierre Menard, author of the Quixote: rewrite a text word for word and have it come
  out different. AST-aware edits and introspection for Elixir repos (Sourceror patches: only the
  bytes a verb names move), as a project of its own so `mix menard.*` runs even while the app
  being edited does not compile.

  The tasks run from THIS project (`bin/menard VERB …` from anywhere), so a path is resolved
  against the caller's directory (`MENARD_CWD`, else the cwd), and the run verbs act in
  `--in DIR` (default: the caller's directory).
  """

  alias Menard.Run.Lock
  alias Menard.Run.Slot

  # `progress` first: a run's progress line starts `{"progress":true`, which the queue's result
  # filter (`Menard.Run.Queue`) leaves out; no other reply has the key
  @first ~w(progress ok did tests failed)

  @last ~w(file version log)

  @lock_stale 10_000
  @strays {__MODULE__, :strays}

  @doc "The directory the caller stood in."
  @spec caller_dir() :: String.t()
  def caller_dir, do: Process.get(:menard_cwd) || System.get_env("MENARD_CWD") || File.cwd!()

  @doc """
  `name` as the calling session set it (the hello of `Menard.MCP.Socket`'s connection, in the
  call's process), else as this VM's env has it. A VM every session shares has none of its own.
  """
  @spec session_env(String.t()) :: String.t() | nil
  def session_env(name), do: Map.get(Process.get(:menard_session, %{}), name) || System.get_env(name)

  @doc """
  This menard as a shell runs it, by its path. Whatever menard tells an agent to run, it names by
  this: a plugin's `bin/` is the LAST place the harness's shell looks, so a bare `menard` is
  whichever one the PATH holds before it (an older install of the user's, or a stub that says no
  such command). `bin/menard` runs every verb from menard's own root, whoever starts it.
  """
  @spec bin() :: String.t()
  def bin, do: Path.join(File.cwd!(), "bin/menard")

  @doc """
  `verb` as it is run: by `bin/0` where menard runs from its own checkout, and as the mix task
  (`mix menard.VERB`) where it is a project's dependency and has no `bin/` of its own.
  """
  @spec command(String.t()) :: String.t()
  def command(verb), do: if(File.regular?(bin()), do: "#{bin()} #{verb}", else: "mix menard.#{verb}")

  @doc "A path as the caller meant it: absolute stays, relative joins the caller's directory."
  @spec resolve(Path.t()) :: String.t()
  def resolve(path), do: Path.expand(path, caller_dir())

  @doc """
  menard's cache: the versions it handed out, the host formatters' deps. The user's cache directory,
  or `config :menard, :cache_dir` where one is set (menard's own tests, so a run never writes into,
  or prunes, the cache a live session reads).
  """
  @spec cache_dir() :: String.t()
  def cache_dir, do: Application.get_env(:menard, :cache_dir) || :filename.basedir(:user_cache, "menard")

  @doc """
  Where `run` keeps each project's logs: `menard-run` in the temp directory, or `config :menard,
  :log_dir` where one is set (menard's own tests, whose sweeps then read their own logs only).
  """
  @spec log_dir() :: String.t()
  def log_dir, do: Application.get_env(:menard, :log_dir) || Path.join(System.tmp_dir!(), "menard-run")

  @doc "Format `file` in place with the host's own formatter: `Menard.Format.file/2`."
  @spec format(String.t(), keyword()) :: :ok | {:error, String.t()}
  defdelegate format(file, opts \\ []), to: Menard.Format, as: :file

  @doc "Format `content` for `file` without writing, formatter and plugins apart: `Menard.Format.staged/3`."
  @spec format_staged(String.t(), String.t(), keyword()) ::
          {:ok, String.t(), {String.t(), [String.t()]} | nil} | {:error, String.t()}
  defdelegate format_staged(file, content, opts \\ []), to: Menard.Format, as: :staged

  # Every version handed out is kept, so a stale edit can be answered with the diff since it. A
  # week is longer than any session holds a version; older copies go when the next one is kept.
  @doc """
  The version of `content` (`sha256:` + 12 hex), with a copy kept, so a stale edit made against it
  can be answered with the diff since. What every writing verb and `outline` hand out. Twelve: a
  version is one file's state, and the whole hash would be a quarter of a reply's characters.
  """
  @spec remember(String.t()) :: String.t()
  def remember(content) do
    version = version_of(content)
    path = version_path(version)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    # once a VM: a stat of every kept copy on each write and read was 2,733 files a call
    unless :persistent_term.get({__MODULE__, :pruned}, false) do
      :persistent_term.put({__MODULE__, :pruned}, true)
      prune_versions()
    end

    version
  end

  @doc "The kept copies older than a week, gone: longer than any session holds a version."
  @spec prune_versions() :: :ok
  def prune_versions do
    week_ago = System.os_time(:second) - 7 * 24 * 3600

    # a copy another menard pruned between the listing and the stat is already gone, not an error
    for old <- Path.wildcard(Path.join([cache_dir(), "versions", "*"])),
        {:ok, %{mtime: mtime}} <- [File.stat(old, time: :posix)],
        mtime < week_ago,
        do: File.rm(old)

    :ok
  end

  @doc """
  Write `content` to `file` through the staged pipeline: parse-check, format in-memory, diff each
  stage, write the result. Returns `{:ok, reply}` where reply is `%{did, file, version, stages}`:
  one file's part of the reply every writing verb gives (`Menard.Verbs.wrote/2`, docs/live.md).
  `stages` has `:patch` (what the verb changed) and `:formatter`
  (what `mix format` changed after it), each as a list of `%{start, removed, added}` hunks.

  `did` is a human-readable one-liner (`opts[:did]`), `version` is `sha256:` + the hex digest of the
  file after every stage. A format failure is NOT a write failure: the bytes are on disk and
  correct, just not reformatted — the reply says so in `unformatted`, and the `:formatter` stage
  carries the reason. So is an existing Elixir file no project's `mix format` takes
  (`Menard.Format.taken/1`), and any file under `format: false`: it is written as patched.
  `format_as:` is the path whose project formats it, where `file` is a copy of that one
  (`Menard.Scratch`). Nothing is printed: that is a door's business.
  """
  @spec write(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def write(file, content, opts \\ []) do
    did = opts[:did] || "edit #{Path.relative_to_cwd(file)}"
    original = if File.regular?(file), do: File.read!(file), else: ""
    # a private function it adds goes below the public ones, whoever wrote it where
    {content, moved} =
      if Path.extname(file) in [".ex", ".exs"],
        do: Menard.Layout.private_last(original, content),
        else: {content, []}

    with :ok <- fresh(file, original, opts),
         {:ok, patched} <- checked(file, content, original),
         {formatted, split, format_error} =
           staged(opts[:format_as] || file, patched, original, opts[:format] != false),
         :ok <- written(file, formatted, opts) do
      version = remember(formatted)
      # what Claude Code tells an agent after an Edit, and the reason B re-read files A did not
      reply = %{
        did: did,
        file: file,
        version: version,
        stages: stages(original, patched, formatted, split),
        # kept on every write: without it agents read files back after their last edit, and the
        # CLI's caller never sees the MCP instructions; short, as it rides every reply
        note: "the stages are every change: no Read needed"
      }

      reply =
        if moved == [],
          do: reply,
          else: Map.put(reply, :moved, moved)

      {:ok, reply |> lang_said(file) |> unformatted(format_error)}
    end
  end

  @doc """
  Write `content` to `file`, but only if it still parses as Elixir, then format it. The thin
  wrapper over `write/3` for callers that don't need the reply yet. Every edit verb goes through
  here: an AST patch that lands unparseable bytes locks the file out of every other verb.
  """
  @spec checked_write(String.t(), String.t()) :: :ok | {:error, String.t()}
  def checked_write(file, content) do
    case write(file, content) do
      {:ok, _reply} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The HOST project's `mix`, run in `dir` on the host's own toolchain. menard's toolchain is first on
  its PATH, so a bare `mix` built the host with the wrong Elixir: every dep rebuilt, and nothing the
  host's toolchain built would load. With mise installed, `mise exec` picks the host's pins.
  `require:` names an .exs file the host's VM loads before mix starts (`elixir -r FILE -S mix`).
  """
  @spec host_mix(String.t(), [String.t(), ...], keyword()) :: {String.t(), non_neg_integer()}
  def host_mix(dir, args, opts \\ []) do
    {require, opts} = Keyword.pop(opts, :require)
    argv = if require, do: ["elixir", "-r", require, "-S", "mix" | args], else: ["mix" | args]
    host_cmd(dir, argv, Keyword.put(opts, :label, "mix #{hd(args)}"))
  end

  @doc """
  `[exe | args]` as the host's toolchain runs it in `dir`, and a note for the caller when that is
  not the toolchain the host pins: `mise exec` where the host pins one that is installed, else the
  one on PATH. `{:refused, why}` where the host's config pins one that mise does not load: there
  is a right toolchain, and a run on PATH's rebuilt the host's _build on the wrong one. `mise exec`
  installs nothing: a missing tool of the global config is not an install, and mise's warning of
  it is dropped (`MISE_LOG_LEVEL=error`), not the host's output.
  """
  @spec host_argv(String.t(), [String.t()]) :: {[String.t()], String.t()} | {:refused, String.t()}
  def host_argv(dir, argv) do
    case host_toolchain(dir) do
      {:mise, mise} ->
        # error level: a warning ("missing: zig@…", a tool of the global config) is not the host's output
        {[
           "env",
           "MISE_EXEC_AUTO_INSTALL=false",
           "MISE_LOG_LEVEL=error",
           mise,
           "exec",
           "-C",
           dir,
           "--" | argv
         ], ""}

      {:path, nil} ->
        {argv, ""}

      {:path, why} ->
        {argv, "menard: #{why}\n"}

      {:refused, why} ->
        {:refused, why}
    end
  end

  @doc """
  `[exe | args]` run in `dir` on the host's toolchain, as `host_mix/3` runs its mix: `elixir` for
  the formatter, which must not evaluate the host's `mix.exs`. `timeout:` is its deadline in ms;
  past it the process is killed and the status is 124 (137 when it would not stop); `label:` names
  it in the line that says so. `slot: true` starts it behind the machine's job pool (`Menard.Run.Slot`);
  `load: N` runs N busy loops beside it for as long as it runs, started once the slot is held.
  """
  @spec host_cmd(String.t(), [String.t(), ...], keyword()) :: {String.t(), non_neg_integer()}
  def host_cmd(dir, [exe | args], opts \\ []) do
    {timeout, opts} = Keyword.pop(opts, :timeout)
    {label, opts} = Keyword.pop(opts, :label, exe)
    {slot?, opts} = Keyword.pop(opts, :slot, false)
    {watch, opts} = Keyword.pop(opts, :watch)
    {load, opts} = Keyword.pop(opts, :load, 0)
    {slot_env, opts} = Keyword.pop(opts, :slot_env, [])
    opts = Keyword.merge([cd: dir, stderr_to_stdout: true], opts)
    # MENARD_NOTICE names this VM's fd 3 (bin/menard): in the host's VM fd 3 is another file
    run_env = [{"MENARD_RUN", "1"}, {"MENARD_NOTICE", nil} | slot_env]
    opts = Keyword.update(opts, :env, run_env, &(run_env ++ &1))

    case host_argv(dir, [exe | args]) do
      {:refused, why} ->
        {"menard: #{why}\n", 1}

      {argv, note} when slot? ->
        {out, status} =
          run_host(Slot.wrap(Slot.loaded(argv, load), slot_env), opts, timeout, label, note, watch)

        {Slot.strip(out), status}

      {argv, note} ->
        run_host(Slot.loaded(argv, load), opts, timeout, label, note, watch)
    end
  end

  @doc """
  A deadline in ms as the whole seconds `timeout` is given: the nearest, at least one. What is left
  of 10_000ms a millisecond later is 9_999, and rounded down that would be 9s.
  """
  @spec deadline_secs(non_neg_integer()) :: pos_integer()
  def deadline_secs(ms), do: max(div(ms + 500, 1000), 1)

  @doc """
  `term` as JSON can carry it. JSON has no tuple, and the library answers with them (`lines: {3, 9}`):
  encoding one crashed the MCP tool call and `outline --json` alike.

      iex> Menard.jsonable(%{module: "A", lines: {1, 3}, defs: [%{lines: {2, 2}}]})
      %{module: "A", lines: [1, 3], defs: [%{lines: [2, 2]}]}
  """
  @spec jsonable(term()) :: term()
  def jsonable(%{__struct__: _} = struct), do: struct
  def jsonable(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, jsonable(v)} end)
  def jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  def jsonable(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonable()
  def jsonable(text) when is_binary(text), do: if(String.valid?(text), do: text, else: utf8(text, ""))
  def jsonable(other), do: other

  @doc """
  A reply as the JSON both doors write: `jsonable/1`, what happened first (`ok`, `did`, the
  counts) and what is only passed back or opened later last (`file`, `version`, `log`), the rest by
  name. A map's own order was the VM's: `version`'s hash first, and a reader that kept the first 60
  characters (the transcripts: 53 of 64 `cut -c1-60` on clause) saw nothing else.
  """
  @spec encode(term()) :: String.t()
  def encode(reply), do: reply |> jsonable() |> ordered() |> IO.iodata_to_binary()

  @doc """
  Every `{file, version}` still current, or the stale refusal for the first that is not: for the
  verbs that write several files (`rename`, `clause move`), checked before any of them is written.
  """
  @spec check_versions([{String.t(), String.t()}]) :: :ok | {:error, String.t()}
  def check_versions(versions) do
    Enum.reduce_while(versions, :ok, fn {file, version}, :ok ->
      original = if File.regular?(file), do: File.read!(file), else: ""

      case fresh(file, original, version: version) do
        :ok -> {:cont, :ok}
        stale -> {:halt, stale}
      end
    end)
  end

  @doc """
  Write `text` to `file` so a kill mid-write leaves the old file or the new one: a temp file beside
  it, renamed over. A symlink is written through in place, as a rename would replace the link.
  """
  @spec write_file(String.t(), binary()) :: :ok | {:error, File.posix()}
  def write_file(file, text) do
    tmp = "#{file}.menard-#{System.unique_integer([:positive])}.tmp"

    with false <- match?({:ok, %{type: :symlink}}, File.lstat(file)),
         :ok <- writable(file),
         {:tmp, :ok} <- {:tmp, File.write(tmp, text)},
         :ok <- keep_mode(file, tmp),
         :ok <- File.rename(tmp, file) do
      :ok
    else
      true -> File.write(file, text)
      # a writable file in a directory that is not: in place, as File.write was
      {:tmp, {:error, :eacces}} -> File.write(file, text)
      {:tmp, error} -> with _ <- File.rm(tmp), do: error
      {:error, _} = error -> with _ <- File.rm(tmp), do: error
    end
  end

  @doc """
  Run `fun` as the one writer of `file` across menard processes: a lock directory beside it (mkdir
  is atomic) holding a file named for its owner's token. A lock older than `:stale_ms` (10 s) is a
  killed writer's: a waiter removes that one token file by name, then `rmdir`s the lock, which a
  newer writer's token file makes fail, so a live lock is never taken for a dead one. A writer that
  cannot get the lock in `:stale_ms` + 2 s returns an error and does not run `fun`.
  """
  @spec locked(String.t(), (-> result), keyword()) :: result | {:error, String.t()} when result: var
  def locked(file, fun, opts \\ []) do
    stale = Keyword.get(opts, :stale_ms, @lock_stale)
    locked(file, fun, stale, System.monotonic_time(:millisecond) + stale + 2_000)
  end

  @doc """
  How many processes this process's host commands started and left outside their process group,
  killed when the run ended, since the last call; `%{strays: n}` or `%{}`, for the run's reply.
  """
  @spec take_strays() :: %{optional(:strays) => pos_integer()}
  def take_strays do
    case Process.delete(@strays) do
      n when n in [nil, 0] -> %{}
      n -> %{strays: n}
    end
  end

  @doc """
  The processes whose environment holds every one of `marks` (`"NAME=value"`), killed: whatever a
  run started, in or out of its process group, kept the environment it was started with. Returns
  how many it killed.
  """
  @spec kill_env([String.t()]) :: non_neg_integer()
  def kill_env(marks) do
    pids = for {pid, _env} <- env_procs(marks), do: pid
    if pids != [], do: System.cmd("kill", ["-KILL", "--" | pids], stderr_to_stdout: true)
    length(pids)
  end

  @doc "The processes whose environment holds every one of `marks`, each `{pid, %{name => value}}`."
  @spec env_procs([String.t()]) :: [{String.t(), %{String.t() => String.t()}}]
  def env_procs(marks) do
    me = System.pid()

    for dir <- Path.wildcard("/proc/[0-9]*"),
        pid = Path.basename(dir),
        pid != me,
        {:ok, environ} <- [File.read(Path.join(dir, "environ"))],
        vars = String.split(environ, "\0", trim: true),
        Enum.all?(marks, &(&1 in vars)),
        do: {pid, Map.new(vars, &(&1 |> String.split("=", parts: 2) |> List.to_tuple()))}
  end

  @doc false
  @spec kill_group(String.t()) :: non_neg_integer()
  def kill_group(file) do
    with {:ok, text} <- File.read(file),
         [first | _] <- String.split(text, "\n", parts: 2),
         {pid, ""} when pid > 1 <- Integer.parse(first) do
      System.cmd("kill", ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true)
    end

    kill_env(["MENARD_RUN_TAG=#{Path.basename(file)}"])
  end

  # :formatter is what `mix format` alone changed; :plugins, when the host has any, what they
  # (Styler) rewrote after it — so an agent can tell a rewrite it did not ask for from its own edit
  defp stages(original, patched, formatted, nil),
    do:
      told([
        %{stage: :patch, hunks: Menard.Diff.hunks(original, patched)},
        %{stage: :formatter, hunks: Menard.Diff.hunks(patched, formatted)}
      ])

  defp stages(original, patched, formatted, {plain, plugins}) do
    told([
      %{stage: :patch, hunks: Menard.Diff.hunks(original, patched)},
      %{stage: :formatter, hunks: Menard.Diff.hunks(patched, plain)},
      %{stage: :plugins, plugins: plugins, hunks: Menard.Diff.hunks(plain, formatted)}
    ])
  end

  # The stages as news. The caller's own code is not: a patch hunk past a few lines is where it
  # went, `added`/`removed` as counts (a block add of a test came back as 3 KB, its code twice). A
  # hunk that only re-indented is `reindented: n`. A stage after the patch that changed nothing is
  # left out.
  defp told(stages) do
    for %{stage: stage, hunks: hunks} = s <- stages, stage == :patch or hunks != [] do
      %{s | hunks: Enum.map(hunks, &told(stage, &1))}
    end
  end

  # the caller's own code, said back: where it went and how many lines, small hunks too
  defp told(:patch, %{removed: removed, added: added} = h),
    do: %{h | removed: length(removed), added: length(added)}

  defp told(_stage, %{start: start, removed: removed, added: added} = h) do
    if removed != [] and Enum.map(removed, &String.trim/1) == Enum.map(added, &String.trim/1),
      do: %{start: start, reindented: length(added)},
      else: h
  end

  defp checked(file, content, original) do
    with {:ok, patched} <- Menard.Write.checked(file, content),
         :ok <- Menard.Write.together(file, original, patched) do
      {:ok, if(bare_end?(file, original, content), do: content, else: patched)}
    else
      {:error, reason} -> {:error, "refusing to write #{Path.relative_to_cwd(file)} — #{reason}"}
    end
  end

  # a file that had no newline at its end and is no code of a language with a formatter (a VERSION,
  # a fixture) keeps none: the check's newline is for what it parses
  defp bare_end?(file, original, content) do
    original != "" and not String.ends_with?(original, "\n") and not String.ends_with?(content, "\n") and
      Path.extname(file) not in [".ex", ".exs"] and not Menard.Lang.known?(file)
  end

  # An edit computed against a version the file no longer has would overwrite whatever changed it
  # since, so a version given is a version checked (docs/live.md, phase 3). The refusal carries
  # what changed, when menard still has the version it handed out, so the agent can re-sync.
  defp fresh(file, original, opts) do
    expected = opts[:version]
    current = version_of(original)

    if is_nil(expected) or opts[:force] == true or expected == current do
      :ok
    else
      since =
        case File.read(version_path(expected)) do
          {:ok, old} -> "changed since: " <> JSON.encode!(Menard.Diff.hunks(old, original))
          {:error, _} -> "menard has no copy of #{expected} to diff against"
        end

      {:error,
       "stale: #{Path.relative_to_cwd(file)} is no longer #{expected} but #{current}; #{since}. " <>
         "Re-read it and redo the edit, or pass force to write anyway"}
    end
  end

  defp version_of(content),
    do: "sha256:" <> binary_part(Base.encode16(:crypto.hash(:sha256, content), case: :lower), 0, 12)

  defp version_path(version) do
    hex = version |> String.replace_prefix("sha256:", "") |> Path.basename()
    Path.join([cache_dir(), "versions", hex])
  end

  defp lang_said(reply, file) do
    said = [lint: Menard.Lang.lint(file), skipped: Menard.Lang.missing(file)]

    Enum.reduce(said, reply, fn {key, found}, reply ->
      if found == [], do: reply, else: Map.put(reply, key, found)
    end)
  end

  # Written but not formatted is an answer the agent has to see: on stderr alone, the reply looked
  # clean and neither the agent nor its check noticed (a host plugin that would not load here).
  defp unformatted(reply, nil), do: reply

  defp unformatted(reply, reason) do
    # the formatter's stage carries why, there or not (a stage that changed nothing is left out)
    stages =
      if Enum.any?(reply.stages, &(&1.stage == :formatter)),
        do: Enum.map(reply.stages, &if(&1.stage == :formatter, do: Map.put(&1, :error, reason), else: &1)),
        else: reply.stages ++ [%{stage: :formatter, hunks: [], error: reason}]

    Map.merge(reply, %{unformatted: reason, stages: stages})
  end

  # Past its deadline the host's mix is KILLED, not abandoned: a caller that gave up while it kept
  # compiling left it racing the next mix in the same _build ("corrupt atom table"). coreutils
  # `timeout` signals the OS process, which a killed Elixir task never does; without it, no deadline.
  defp bounded_cmd(exe, argv, opts, nil, _label), do: System.cmd(exe, argv, opts)

  defp bounded_cmd(exe, argv, opts, ms, label) do
    secs = deadline_secs(ms)

    case System.find_executable("timeout") do
      nil ->
        System.cmd(exe, argv, opts)

      timeout ->
        case System.cmd(timeout, ["--kill-after=5", "#{secs}", exe | argv], opts) do
          {out, status} when status in [124, 137] ->
            {out <> "\nmenard: #{label} did not finish in #{secs}s, and was stopped", status}

          done ->
            done
        end
    end
  end

  # `mise exec` installs a pinned tool that is missing, and for Erlang that is a source build: minutes
  # of kerl, which fail on a machine without its build deps, before the verb answered ok:false with no
  # reason. MISE_EXEC_AUTO_INSTALL=false did not stop it (mise 2026.8). So ask first: a host that pins
  # a toolchain that is not installed gets the mix on PATH, and is told why.
  defp host_toolchain(dir) do
    case System.find_executable("mise") do
      nil -> {:path, nil}
      mise -> mise_toolchain(mise, dir)
    end
  end

  # A config in `dir` or above it that pins erlang or elixir, which mise did not load (ignored,
  # untrusted, another HOME's settings): refused, where the mix on PATH would run in silence on
  # menard's own toolchain and rebuild the project's _build
  defp unpinned(dir) do
    dir
    |> Path.expand()
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.take_while(&(&1 != Path.dirname(&1)))
    |> Enum.flat_map(fn d ->
      Enum.map(~w(mise.toml .mise.toml .config/mise.toml .tool-versions), &Path.join(d, &1))
    end)
    |> Enum.find(&(File.regular?(&1) and File.read!(&1) =~ ~r/^\s*(erlang|elixir)\b/m))
    |> case do
      nil ->
        {:path, nil}

      config ->
        {:refused,
         "#{config} pins erlang or elixir, but mise does not load it, so nothing ran: menard's own " <>
           "toolchain would rebuild the host's _build on the wrong one. `mise trust #{config}` if " <>
           "it is untrusted, then run it again"}
    end
  end

  defp mise_toolchain(mise, dir) do
    # stderr dropped, not merged: it would break the JSON, and what mise says of a config it cannot
    # read reaches the agent through `exec`'s own run
    with {out, 0} <-
           System.cmd("sh", [
             "-c",
             ~s(exec "$@" 2>/dev/null),
             "sh",
             mise,
             "ls",
             "--current",
             "--json",
             "-C",
             dir
           ]),
         {:ok, %{} = tools} <- JSON.decode(out) do
      # pinned by the host: a config in its dir or above it. mise's global default is not the host's,
      # and any tool counts, not only erlang: a zig repo's [env] (its own ZIG_GLOBAL_CACHE_DIR) is
      # only set under `mise exec`. The mix on PATH is the one the agent's own `mix` runs: two
      # toolchains in one _build rebuild every dep the other built, each time either runs.
      pinned =
        for {tool, versions} <- tools,
            %{"source" => %{"path" => path}} = v <- versions,
            String.starts_with?(Path.expand(dir) <> "/", Path.dirname(path) <> "/"),
            do: {tool, v}

      missing = for {tool, %{"installed" => false} = v} <- pinned, do: "#{tool} #{v["version"]}"

      cond do
        pinned == [] ->
          unpinned(dir)

        missing == [] ->
          {:mise, mise}

        true ->
          {:path, "#{Enum.join(missing, ", ")} pinned here is not installed, so this ran the mix on PATH"}
      end
    else
      # mise could not say: let `exec` decide, as before
      _ -> {:mise, mise}
    end
  end

  # a test's output is the host's bytes: one that is no UTF-8 is said as it would be written
  defp utf8(<<char::utf8, rest::binary>>, acc), do: utf8(rest, <<acc::binary, char::utf8>>)

  defp utf8(<<byte, rest::binary>>, acc),
    do: utf8(rest, acc <> "\\x" <> String.pad_leading(Integer.to_string(byte, 16), 2, "0"))

  defp utf8("", acc), do: acc

  defp ordered(%{__struct__: _} = struct), do: JSON.encode!(struct)

  defp ordered(map) when is_map(map) do
    pairs =
      map
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort_by(fn {k, _} -> rank(k) end)
      |> Enum.map(fn {k, v} -> [JSON.encode!(k), ?:, ordered(v)] end)

    [?{, Enum.intersperse(pairs, ?,), ?}]
  end

  defp ordered(list) when is_list(list), do: [?[, list |> Enum.map(&ordered/1) |> Enum.intersperse(?,), ?]]
  defp ordered(other), do: JSON.encode!(other)

  defp rank(key) do
    cond do
      i = Enum.find_index(@first, &(&1 == key)) -> {0, i, ""}
      i = Enum.find_index(@last, &(&1 == key)) -> {2, i, ""}
      true -> {1, 0, key}
    end
  end

  defp run_host([exe | argv], opts, timeout, label, note, watch) do
    # stdin is /dev/null: the port's own stays open and never says anything, so a prompt (`mix
    # deps.get` asking "Shall I install Hex? [Yn]") waited forever. System.cmd cannot redirect it;
    # `sh` can, and its `exec` leaves no shell between the deadline's kill and the mix.
    # Output goes to a file, not the port's pipe: the port's exit_status waits for end of file on
    # that pipe, so a grandchild that outlived the command and inherited it held `run` as long as it lived.
    # the OS pid too: unique_integer is unique in one VM, and every menard VM shares the tmp dir
    file =
      Path.join(System.tmp_dir!(), "menard-host-#{System.pid()}-#{System.unique_integer([:positive])}.out")

    # With setsid the command leads its own process group, whose id is the pid `sh` wrote: whatever
    # it started (zig's build runner) dies with it when the run ends or times out, not only the
    # command itself.
    # The output file's first line is that pid, which `read_out` leaves out.
    # `setsid -w` forks when its caller already leads a group, and waits for the child, whose pid
    # is the group's.
    {launcher, argv} =
      case System.find_executable("setsid") do
        nil ->
          {"sh", ["-c", ~s(out=$1; shift; exec "$@" </dev/null >"$out" 2>&1), "sh", file, exe | argv]}

        setsid ->
          {setsid,
           [
             "-w",
             "sh",
             "-c",
             ~s(out=$1; shift; echo $$ >"$out"; exec "$@" </dev/null >>"$out" 2>&1),
             "sh",
             file,
             exe | argv
           ]}
      end

    # Told to the lock of the run this process holds, which kills the group if the run is killed.
    # Not covered: a kill before `sh` writes its pid, and a host with no `setsid` (no pid line).
    Lock.track(opts[:cd], file)
    opts = Keyword.update(opts, :env, [], &[{"MENARD_RUN_TAG", Path.basename(file)} | &1])

    parent = self()

    watcher =
      if watch do
        spawn_link(fn ->
          Process.put(:strays_to, parent)
          watching(file, watch, 0, "")
        end)
      end

    try do
      {rest, status} = bounded_cmd(launcher, argv, opts, timeout, label)
      stop_watching(watcher)
      add_strays(drain_strays(kill_group(file)))
      {note <> read_out(file) <> rest, status}
    after
      kill_group(file)
      File.rm(file)
    end
  end

  # `watch` is given each complete line the command has written, as it writes them, and answers
  # `:halt` to have the command's process group killed. The pid line the output file starts with is
  # not one of them.
  defp watching(file, watch, offset, held) do
    {offset, held} = watched(file, watch, offset, held)

    receive do
      {:stop, from} ->
        {_offset, rest} = watched(file, watch, offset, held)
        if rest != "", do: watch.([rest], "")
        send(from, :stopped)
    after
      500 -> watching(file, watch, offset, held)
    end
  end

  defp watched(file, watch, offset, held) do
    case File.read(file) do
      {:ok, text} when byte_size(text) > offset ->
        new = binary_part(text, offset, byte_size(text) - offset)
        [rest | done] = (held <> new) |> String.split("\n") |> Enum.reverse()
        done = Enum.reverse(done)
        # the first line of the file is the group's pid, when there is a `setsid`
        done = if offset == 0 and System.find_executable("setsid"), do: Enum.drop(done, 1), else: done
        if watch.(done, new) == :halt, do: halted(file)
        {byte_size(text), rest}

      _ ->
        if watch.([], "") == :halt, do: halted(file)
        {offset, held}
    end
  end

  defp stop_watching(nil), do: :ok

  defp stop_watching(watcher) do
    send(watcher, {:stop, self()})
    receive do: (:stopped -> :ok)
  end

  defp read_out(file) do
    case File.read(file) do
      {:ok, text} ->
        if System.find_executable("setsid"),
          do: text |> String.split("\n", parts: 2) |> List.last(),
          else: text

      {:error, _} ->
        ""
    end
  end

  # An Elixir file no project's formatter takes keeps the lines it has: formatted with the
  # defaults, a one-line edit rewrote the whole file. A new file has no lines to keep.
  defp staged(_file, patched, _original, false),
    do: {patched, nil, "no_format: written as it is, not formatted"}

  defp staged(file, patched, original, true) do
    with true <- original != "" and Path.extname(file) in [".ex", ".exs"],
         {:error, why} <- Menard.Format.taken(file) do
      {patched, nil, why <> ": written as it is, not formatted"}
    else
      _ -> staged(file, patched)
    end
  end

  defp staged(file, patched) do
    case format_staged(file, patched) do
      {:ok, f, split} -> {f, split, nil}
      {:error, reason} -> {patched, nil, reason}
    end
  end

  # a sandbox whose scratch dir is read-only: a sentence, where File.write! gave its stack trace
  defp written(file, text, opts) do
    locked(file, fn ->
      # the check in write/3 ran before the formatter; a writer that landed since is not overwritten
      with :ok <- fresh(file, current(file), opts),
           {:error, reason} <- write_file(file, text),
           do: {:error, "cannot be written: #{:file.format_error(reason)}"}
    end)
  end

  defp current(file), do: if(File.regular?(file), do: File.read!(file), else: "")

  defp locked(file, fun, stale, deadline) do
    lock = file <> ".menard-lock"
    token = "owner.#{System.os_time(:nanosecond)}-#{System.pid()}-#{System.unique_integer([:positive])}"

    case File.mkdir(lock) do
      :ok ->
        taken(file, fun, stale, deadline, lock, token)

      {:error, :eexist} ->
        if System.monotonic_time(:millisecond) < deadline do
          break_stale(lock, stale) || Process.sleep(10)
          locked(file, fun, stale, deadline)
        else
          {:error, "cannot be written: #{Path.relative_to_cwd(lock)} is held by another writer"}
        end

      # no lock to be had (a read-only directory): the write itself will say why
      {:error, _} ->
        fun.()
    end
  end

  defp taken(file, fun, stale, deadline, lock, token) do
    case File.write(Path.join(lock, token), "") do
      :ok -> sole(file, fun, stale, deadline, lock, token)
      # a breaker's rmdir took the lock between our mkdir and this write: not ours, take it again
      {:error, :enoent} -> locked(file, fun, stale, deadline)
      {:error, reason} -> not_taken(lock, reason)
    end
  end

  # Our write may have gone into a newer taker's directory (ours was rmdir'd and made again between
  # the mkdir and the write); the lock is ours only with no token beside ours, and anyone writing
  # later sees ours.
  defp sole(file, fun, stale, deadline, lock, token) do
    if File.ls(lock) == {:ok, [token]} do
      held(lock, token, fun)
    else
      release(lock, token)
      Process.sleep(:rand.uniform(10))
      locked(file, fun, stale, deadline)
    end
  end

  defp held(lock, token, fun) do
    fun.()
  after
    release(lock, token)
  end

  defp not_taken(lock, reason) do
    File.rmdir(lock)
    {:error, "cannot be written: lock not taken: #{:file.format_error(reason)}"}
  end

  defp release(lock, token) do
    File.rm(Path.join(lock, token))
    File.rmdir(lock)
  end

  defp stale?(lock, stale) do
    case File.stat(lock, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime < System.os_time(:second) - div(stale, 1000)
      {:error, _} -> false
    end
  end

  # Nothing here acts on a name it only looked at: the age is the token file's own, the rm names
  # that one file (no other writer's has its name), and rmdir fails on a lock with any file in it.
  # A taker's lock emptied between its mkdir and its write is its to take again.
  defp break_stale(lock, stale) do
    case File.ls(lock) do
      {:ok, [token]} ->
        stale?(Path.join(lock, token), stale) and File.rm(Path.join(lock, token)) == :ok and rmdir(lock)

      {:ok, []} ->
        stale?(lock, stale) and rmdir(lock)

      _ ->
        false
    end
  end

  defp rmdir(lock), do: File.rmdir(lock) == :ok

  # a rename ignores the file's own mode: a read-only file stays refused, as File.write was
  defp writable(file) do
    case File.stat(file) do
      {:ok, %{access: access}} when access in [:write, :read_write] -> :ok
      {:ok, _} -> {:error, :eacces}
      {:error, _} -> :ok
    end
  end

  defp keep_mode(file, tmp) do
    case File.stat(file) do
      {:ok, %{mode: mode}} -> File.chmod(tmp, Bitwise.band(mode, 0o7777))
      {:error, _} -> :ok
    end
  end

  # What a run's commands started and moved out of their group, killed: the watcher's halts (sent
  # from its process) and the end-of-run sweep, kept for the run's reply as `strays`.
  defp drain_strays(n) do
    receive do
      {:strays, m} -> drain_strays(n + m)
    after
      0 -> n
    end
  end

  defp add_strays(n), do: Process.put(@strays, (Process.get(@strays) || 0) + n)

  defp halted(file) do
    n = kill_group(file)
    if n > 0, do: send(Process.get(:strays_to), {:strays, n})
  end
end
