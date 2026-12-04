# only with the optional anubis_mcp, like Menard.MCP
if Code.ensure_loaded?(Anubis.Server) do
  defmodule Menard.MCP.Reply do
    @moduledoc false
    alias Anubis.Server.Response
    alias Menard.Run.Queue
    alias Menard.Verbs

    require Logger

    @type reply :: {:reply, Response.t(), Anubis.Server.Frame.t()}

    @doc "The tool's answer: `payload` as menard's JSON."
    @spec ok(Anubis.Server.Frame.t(), term()) :: reply()
    def ok(frame, payload), do: {:reply, Response.text(Response.tool(), Menard.encode(payload)), frame}
    @doc "The tool's answer as an error carrying `message`."
    @spec fail(Anubis.Server.Frame.t(), String.t()) :: reply()
    def fail(frame, message), do: {:reply, Response.error(Response.tool(), message), frame}

    @doc "A verb's result (`Menard.Verbs`) as the tool's answer: the reply as is, the reason as a tool error."
    @spec answer(Anubis.Server.Frame.t(), Verbs.result()) :: reply()
    def answer(frame, {:ok, reply}), do: ok(frame, reply)
    def answer(frame, {:error, reason}), do: fail(frame, reason)

    @doc "The tool's params as the verb takes them: every path resolves under the launch root."
    @spec params(map()) :: map()
    def params(params), do: Map.put(params, :root, Menard.MCP.root())

    @doc """
    Every tool's body: the noun's verb run on the params, its result the answer. `run` is told its
    deadline, so the host's mix is killed short of the tool's own and the reply says what it was
    doing, where the call would have gone silent while mix kept running. `hook` answers the
    harness, which reads the text as a command hook's stdout: a JSON object, or nothing to say; a
    file that could not be formatted blocks, which is how its reason reaches the agent.
    """
    @spec call(module(), map(), Anubis.Server.Frame.t(), pos_integer()) :: reply()
    def call(Verbs.Run = verbs, params, frame, ms) do
      params = params(params)

      cond do
        params[:verb] in ["status", "last", "cancel"] ->
          answer(frame, verbs.run(Map.put(params, :timeout, ms - 20_000)))

        # kept here, so it says where it is stopped, and that leaving `wait` out detaches it instead
        params[:wait] == true ->
          answer(frame, noted(verbs.run(Map.put(params, :timeout, ms - 20_000)), ms))

        true ->
          # past `Queue.early/0` the caller is answered `queued` and the run goes on, stopped only if it stalls
          dir = with {:ok, dir} <- Verbs.resolve(params[:dir] || ".", params), do: dir

          answer(
            frame,
            Queue.within(if(is_binary(dir), do: dir, else: "."), fn -> verbs.run(params) end)
          )
      end
    end

    def call(Verbs.Hook = verbs, params, frame, _ms) do
      # this server outlives the call: what can wait (credo) answers with the session's next one
      case verbs.run(Map.put(params, :async, true)) do
        {:ok, %{context: text, event: event}} -> ok(frame, Menard.Hook.context(text, event))
        {:ok, %{problem: text}} -> ok(frame, %{decision: "block", reason: text})
        {:ok, %{deny: text}} -> ok(frame, Menard.Hook.denial(text))
        {:ok, %{rewrite: input} = reply} -> ok(frame, Menard.Hook.rewrite(input, reply[:note]))
        {:ok, %{}} -> ok(frame, %{})
      end
    end

    # a file's outline is its text, as the CLI prints it: as JSON it is half again the characters;
    # `json: true` is the map
    def call(Verbs.Outline = verbs, params, frame, _ms)
        when not is_map_key(params, :json) or :erlang.map_get(:json, params) != true do
      case Verbs.call(verbs, params(params)) do
        {:ok, %{modules: _, file: _, version: _} = reply} ->
          {:reply, Response.text(Response.tool(), verbs.text(reply)), frame}

        # a Zig file's outline
        {:ok, %{decls: _, file: _, version: _} = reply} ->
          {:reply, Response.text(Response.tool(), verbs.text(reply)), frame}

        other ->
          answer(frame, other)
      end
    end

    # a writing verb's `then` run is killed short of the call's deadline, as `run` is: a run stuck
    # for a job slot answers `queued` beside the write, where the deadline would drop both
    def call(verbs, %{then: then} = params, frame, ms) when is_binary(then) and then != "",
      do:
        answer(
          frame,
          Verbs.call(verbs, params |> params() |> Map.put(:timeout, run_bound(ms, verbs, params)))
        )

    def call(verbs, params, frame, _ms), do: answer(frame, Verbs.call(verbs, params(params)))

    @doc """
    A call's bound: the tool's own, but an `edit` with no `then` is seconds of work, bounded as
    any verb. Its 600s are for the tests a `then` runs, and a small write must not go silent past
    the client's 120s.
    """
    @spec deadline(pos_integer(), module(), map()) :: pos_integer()
    def deadline(ms, Verbs.Edit, params) when not is_map_key(params, :then) or params.then in [nil, ""],
      do: min(ms, Verbs.Noun.deadline(%{}))

    # any writing verb's `then` runs tests: the run's bound, not the write's
    def deadline(ms, _verbs, %{then: then}) when is_binary(then) and then != "",
      do: max(ms, Verbs.Noun.deadline(Verbs.Run.noun()))

    def deadline(ms, _verbs, _params), do: ms

    @doc "The time a writing verb's `then` run gets: the call's bound (`deadline/3`) less the 20s its reply needs."
    @spec run_bound(pos_integer(), module(), map()) :: pos_integer()
    def run_bound(ms, verbs, params), do: deadline(ms, verbs, params) - 20_000

    @doc """
    The newest mtime of `files`, 0 where none can be read. A reinstall removes files while this
    lists them: one gone between the listing and its stat is no source, not a crash of the server.
    """
    @spec newest_mtime([Path.t()]) :: non_neg_integer()
    def newest_mtime(files) do
      for file <- files, {:ok, stat} <- [File.stat(file, time: :posix)], reduce: 0 do
        newest -> max(newest, stat.mtime)
      end
    end

    @doc """
    Working on menard itself, its source changes under the server, and a server that kept the code
    it started with ran none of the fixes made since (hooks included: they are calls to it). So a
    call first builds menard as it is now (bin/menard, as any verb is built, the last good build kept
    where an edit half applied does not compile) and loads the modules that changed. An installed
    menard's source does not change: this is a stat of each file.

    A plugin reinstall puts another directory where the install was, under the servers of every
    open session, and Claude Code does not start again a server that stopped. So the server takes
    the new install up as it does changed source; while that is not there yet (no source: a stamp
    of 0) it answers from the code it has loaded, all of it since `loaded!/0`.

    A plugin update installs the new version to a directory of its own beside this one, which
    stays. Once Claude Code's `installed_plugins.json` no longer names this install but names
    another beside it, the server builds that one and runs from its build: the code path moves
    there and every module whose beam differs is loaded from it.
    """
    @spec fresh() :: :ok
    def fresh do
      stamp = newest_source()

      cond do
        superseded() ->
          :global.trans({__MODULE__, :fresh}, &take_up/0)

        stamp > 0 and (stamp > loaded() or moved?()) ->
          :global.trans({__MODULE__, :fresh}, fn -> compile(stamp) end)

        true ->
          :ok
      end

      :ok
    end

    @doc """
    How the server is started. Anubis gives a request 30s and, past it, writes no response at all:
    a `run check`, or an `edit` whose `then` ran a slow test file, did its work and never answered.
    Every tool answers within its own deadline (`bounded/4`), so the transport waits past the
    longest of them.

    Anubis also ends a session idle for 30 minutes, and a stdio client never initializes again, so
    every later call goes unanswered. The session lasts as long as a timer can: 2^32 - 1 ms, 49 days.
    """
    @spec transport() :: keyword()
    def transport,
      do: [
        transport: :stdio,
        request_timeout: Verbs.Noun.deadline(Verbs.Run.noun()) + 30_000,
        session_idle_timeout: idle()
      ]

    @doc "What the server runs, stamped as current: called once it has started."
    @spec loaded!() :: :ok
    def loaded! do
      preload()
      :persistent_term.put({__MODULE__, :install}, install())
      :persistent_term.put({__MODULE__, :loaded}, newest_source())
    end

    # Every tool runs under a deadline: over stdio a call that never returns is a server gone
    # silent, and one went past Claude Code's 120s.
    @doc "`tool`'s call on `params`, answered within `ms` ms or with why it did not finish."
    @spec bounded(module(), map(), Anubis.Server.Frame.t(), pos_integer()) :: reply()
    def bounded(tool, params, frame, ms) do
      fresh()
      Menard.Calls.run(fn -> within(tool, params, frame, ms) end)
    end

    @doc """
    The install that replaces this one: not named in installed_plugins.json any more, and another
    in the same plugin's directory is. A dev checkout is in none, and never superseded.
    """
    @spec superseded() :: Path.t() | nil
    def superseded do
      here = root()

      with {:ok, text} <- File.read(installed_plugins()),
           {:ok, %{"plugins" => %{} = plugins}} <- JSON.decode(text),
           paths = for({_, installs} <- plugins, %{"installPath" => p} <- List.wrap(installs), do: p),
           false <- here in paths do
        Enum.find(paths, &(Path.dirname(&1) == Path.dirname(here) and takeable?(&1)))
      else
        _ -> nil
      end
    end

    defp loaded, do: :persistent_term.get({__MODULE__, :loaded}, 0)

    # The directory menard runs from, as the filesystem knows it: a reinstall puts another there
    defp install, do: identity(root())

    defp identity(dir) do
      case File.stat(dir) do
        {:ok, %{major_device: device, inode: inode}} -> {device, inode}
        {:error, _} -> nil
      end
    end

    defp moved?, do: install() != :persistent_term.get({__MODULE__, :install}, install())

    # Every module of the build, loaded while it is on disk: one first called mid-reinstall is not
    # there to load, and the session died on the module that words its own errors.
    defp preload do
      for dir <- :code.get_path(),
          dir = List.to_string(dir),
          String.starts_with?(dir, root()),
          beam <- Path.wildcard(Path.join(dir, "*.beam")) do
        :code.ensure_loaded(beam |> Path.basename(".beam") |> String.to_atom())
      end
    end

    # Again under the lock: a call that waited on another's build has nothing left to do.
    defp compile(stamp) do
      if stamp > loaded() or moved?(), do: compiled(stamp)
    end

    # The server is a bare `elixir -pa …/ebin` (bin/menard), no mix in it: bin/menard builds, as it
    # does before any verb, and the beams it wrote are loaded over the ones running. A module new
    # since loads from the path when first called. A build that failed leaves what is loaded: a
    # module purged for a beam that is not there is a module gone.
    defp compiled(stamp) do
      # a replaced install took this VM's directory with it, and nothing starts from one deleted
      File.cd(root())

      reloaded =
        with {_, 0} <-
               System.cmd(Path.join(root(), "bin/menard"), ["version"], build(root())) do
          Menard.Calls.alone(&reload_modified/0)
        end

      # one that gave way to calls in flight is tried again at a later call
      if reloaded != {:error, :busy} do
        :persistent_term.put({__MODULE__, :install}, install())
        :persistent_term.put({__MODULE__, :loaded}, stamp)
      end
    end

    defp reload_modified do
      for module <- :code.modified_modules() do
        :code.purge(module)
        :code.load_file(module)
      end
    end

    # a build, run from the checkout: the launcher's door, this server's own, would answer instead
    defp build(dir), do: [stderr_to_stdout: true, cd: dir, env: [{"MENARD_CWD", dir}]]

    defp installed_plugins do
      config = System.get_env("CLAUDE_CONFIG_DIR") || Path.expand("~/.claude")
      Path.join(config, "plugins/installed_plugins.json")
    end

    # an install whose build failed is tried again once it is reinstalled, not on every call
    defp takeable?(dir) do
      File.regular?(Path.join(dir, "bin/menard")) and
        {dir, identity(dir)} != :persistent_term.get({__MODULE__, :failed}, nil)
    end

    # again under the lock: a call that waited on another's take-up has nothing left to do
    defp take_up do
      if new = superseded(), do: take_up(new)
    end

    # A module unchanged stays as loaded, from the install it was first loaded from, which is still
    # there: a reload of one a process is running would kill that process on the next. One loaded
    # from any earlier install, not only the one just left, is compared with the new one's beam:
    # else a module unchanged by one update and changed by the next stays old beside new callers.
    defp take_up(new) do
      old = root()
      build = Path.relative_to(Path.expand("../..", Application.app_dir(:menard)), old)

      with {_, 0} <- System.cmd(Path.join(new, "bin/menard"), ["version"], build(new)),
           [_ | _] = ebins <- Path.wildcard(Path.join([new, build, "lib/*/ebin"])) do
        # one that gave way to calls in flight is tried again at a later call
        Menard.Calls.alone(fn -> moved(old, new, ebins) end)
      else
        failed ->
          :persistent_term.put({__MODULE__, :failed}, {new, identity(new)})
          Logger.warning("menard: #{new} did not build, so this server stays on #{old}: #{inspect(failed)}")
      end
    end

    defp moved(old, new, ebins) do
      others = Enum.reject(:code.get_path(), &String.starts_with?(List.to_string(&1), old <> "/"))
      true = :code.set_path(Enum.map(ebins, &String.to_charlist/1) ++ others)
      installs = Path.dirname(old) <> "/"

      for {module, file} <- :code.all_loaded(),
          is_list(file),
          String.starts_with?(List.to_string(file), installs),
          beam = :code.where_is_file(~c"#{module}.beam"),
          is_list(beam),
          {:ok, {_, md5}} <- [:beam_lib.md5(beam)],
          md5 != module.module_info(:md5) do
        :code.purge(module)
        :code.load_file(module)
      end

      File.cd(new)
      :persistent_term.put({__MODULE__, :install}, install())
      :persistent_term.put({__MODULE__, :loaded}, newest_source())
    end

    # menard's checkout: its build is ROOT/_build/ENV/lib/menard
    defp root, do: Path.expand("../../../..", Application.app_dir(:menard))

    defp newest_source do
      mix = Path.join(root(), "mix.exs")

      if File.regular?(mix) and File.regular?(Path.join(root(), "bin/menard")) do
        newest_mtime([mix | Path.wildcard(Path.join(root(), "lib/**/*.ex"))])
      else
        0
      end
    end

    # MENARD_MCP_IDLE_MS is the tests' way to end a session: nothing else ends one from outside
    defp idle do
      case Integer.parse(System.get_env("MENARD_MCP_IDLE_MS", "")) do
        {ms, ""} when ms > 0 -> ms
        _ -> 0xFFFFFFFF
      end
    end

    defp within(tool, params, frame, ms) do
      caller = self()
      tag = make_ref()
      # the caller's directory is its process's (`Menard.caller_dir/0`), and goes with the call
      cwd = Process.get(:menard_cwd)
      # and the session's env, which a connection to a VM every session shares said in its hello
      session = Map.get(frame.assigns, :menard_session)

      # Monitored, not linked: in a linked Task, an exit the tool did not catch (or a process it had
      # linked dying) took the server's own process with it. A raise, a throw or an exit is an answer,
      # with the trace that says where in menard it came from.
      {pid, monitor} =
        spawn_monitor(fn ->
          if cwd, do: Process.put(:menard_cwd, cwd)
          if session, do: Process.put(:menard_session, session)

          reply =
            try do
              tool.call(params, frame)
            catch
              kind, reason -> fail(frame, Exception.format(kind, reason, __STACKTRACE__))
            end

          send(caller, {tag, reply})
        end)

      receive do
        {^tag, reply} ->
          Process.demonitor(monitor, [:flush])
          reply

        {:DOWN, ^monitor, :process, ^pid, reason} ->
          fail(frame, "#{inspect(tool)} died: #{Exception.format_exit(reason)}")
      after
        ms ->
          Process.exit(pid, :kill)
          Process.demonitor(monitor, [:flush])

          # an answer that came in as the clock ran out is not left in the server's mailbox
          receive do
            {^tag, _late} -> :ok
          after
            0 -> :ok
          end

          fail(
            frame,
            "#{inspect(tool)} did not finish in #{ms / 1000}s. It may have written its file: read it before retrying"
          )
      end
    end

    defp noted({:ok, %{} = reply}, ms) do
      {:ok,
       Map.put(
         reply,
         :wait,
         "held here and stopped at #{div(ms - 20_000, 1000)}s; without `wait` the run detaches after #{div(Queue.early(), 1000)}s and is stopped only if it stalls"
       )}
    end

    defp noted(other, _ms), do: other
  end

  # Every tool, made from its noun (`Menard.Verbs.Noun`): the noun's `doc` is what an agent reads
  # before its first call, its `fields` the schema, and the tool's answer its verb's result.
  for verbs <- Menard.Verbs.Noun.modules() do
    noun = Menard.Verbs.Noun.of(verbs)

    fields =
      for {name, type, opts} <- noun.fields,
          do: quote(do: field(unquote(name), unquote(Macro.escape(type)), unquote(opts)))

    defmodule Module.concat(Menard.MCP, Macro.camelize(noun.name)) do
      @moduledoc noun.doc
      use Anubis.Server.Component, type: :tool

      alias Menard.MCP.Reply

      @verbs verbs
      @deadline Menard.Verbs.Noun.deadline(noun)

      schema do
        (unquote_splicing(fields))
      end

      @impl true
      def execute(params, frame),
        do: Reply.bounded(__MODULE__, params, frame, Reply.deadline(@deadline, @verbs, params))

      def call(params, frame), do: Reply.call(@verbs, params, frame, @deadline)
    end
  end
end
