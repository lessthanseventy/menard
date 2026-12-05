# anubis_mcp is optional: a host that takes menard as a library has no MCP door, and none of its
# deps (finch, mint, …) either. Without it these modules are not defined at all.
if Code.ensure_loaded?(Anubis.Server) do
  defmodule Menard.MCP do
    @moduledoc """
    The standalone door: a stdio MCP server exposing the SAME `Menard.*` functions to any harness —
    Claude Code, an editor, an agent of your own. No identity: every path is scoped to the ROOT the
    server was launched for (`MENARD_ROOT`, else the cwd); a path outside it is refused.

        claude mcp add menard -- /path/to/menard/bin/menard mcp
    """
    alias Anubis.MCP.Error
    alias Anubis.Server.Handlers
    alias Menard.Verbs.Noun

    use Anubis.Server,
      name: "menard",
      version: Mix.Project.config()[:version],
      capabilities: [:tools],
      # an agent reads this before its first call, instead of learning it from the guard
      instructions: """
      Several replacements of text, in one file or many, are ONE call to edit, where you would
      write a script (python, sed): each text is found exactly once or the call is refused and
      says which, nothing is written unless all of it is, and `then: "test"` runs the tests of what it changed after.
      The other tools are for where grep, sed and Edit guess: a rename across files (rename), who
      calls a function (find), a function moved with its docs (clause move), a module split into
      several in one call (clause split), one function out of a file too big to read (outline,
      then clause get). Every Elixir file written, by any tool or command, is formatted after. A
      clause is addressed by its head, a test or describe by its label. A write's reply is every
      change it made: no need to Read the file back. Finish on run {verb: "check"}: format,
      warnings-as-errors and the tests in one JSON line.
      """

    component(Menard.MCP.Edit, name: "edit")
    component(Menard.MCP.Write, name: "write")
    component(Menard.MCP.Rename, name: "rename")
    component(Menard.MCP.Clause, name: "clause")
    component(Menard.MCP.Stmt, name: "stmt")
    component(Menard.MCP.Directive, name: "directive")
    component(Menard.MCP.Attr, name: "attr")
    component(Menard.MCP.Block, name: "block")
    component(Menard.MCP.Module, name: "module")
    component(Menard.MCP.Deps, name: "deps")
    component(Menard.MCP.Outline, name: "outline")
    component(Menard.MCP.Find, name: "find")
    component(Menard.MCP.Git, name: "git")
    component(Menard.MCP.Run, name: "run")
    component(Menard.MCP.Mutate, name: "mutate")
    component(Menard.MCP.Hook, name: "hook")

    # A call the schema refuses is a protocol error, "Invalid params", its why in the error's data,
    # which Claude Code does not show. The same refusal as a tool error puts the why where the agent
    # reads.
    # A key the schema does not name it drops, and the call runs without it: `run` given `files`
    # for `args` ran the whole suite.
    @impl Anubis.Server
    def handle_request(%{"method" => "tools/call"} = request, frame) do
      tool = get_in(request, ["params", "name"])
      given = get_in(request, ["params", "arguments"]) || %{}

      case unknown(tool, given) do
        [] -> call(request, tool, given, frame)
        extra -> refuse(tool, "no key #{Enum.join(extra, ", ")}", given, frame)
      end
    end

    def handle_request(request, frame), do: Handlers.handle(request, __MODULE__, frame)

    @doc """
    The directory every path resolves under: where the session stands now (`Menard.Hook.session_dir/2`),
    else where it started.
    """
    @spec root() :: String.t()
    def root do
      session = Menard.session_env("CLAUDE_CODE_SESSION_ID")

      (session && Menard.Hook.session_dir(session)) || Menard.session_env("MENARD_ROOT") ||
        Menard.caller_dir()
    end

    @doc "A path under the root or in a sibling checkout under the home, or a refusal (`Menard.Verbs.resolve/2`)."
    @spec resolve(String.t()) :: {:ok, String.t()} | {:error, String.t()}
    def resolve(path), do: Menard.Verbs.resolve(path, %{root: root()})

    @doc "Every path resolved, globs expanded, or the first refusal — no partial edits."
    @spec resolve_all([String.t()]) :: {:ok, [String.t()]} | {:error, String.t()}
    def resolve_all(paths), do: Menard.Verbs.resolve_all(paths, %{root: root()})

    defp call(request, tool, given, frame) do
      case Handlers.handle(request, __MODULE__, frame) do
        {:error, %Error{reason: :invalid_params, data: %{message: why}}, frame} ->
          refuse(tool, why, given, frame)

        other ->
          other
      end
    end

    # what the tool takes beside what came: the schema's word for a wrong key inside a list
    # (`edits: [{file, search, replace}]`) is nothing at all, and for a wrong key at the top
    # (`name` for `target`) only the field it left empty
    defp refuse(tool, why, given, frame) do
      text = "#{tool}: #{why}\n#{tool} takes: #{takes(tool)}; given: #{keys(given)}"
      {:reply, %{"content" => [%{"type" => "text", "text" => text}], "isError" => true}, frame}
    end

    defp unknown(tool, given) do
      case fields(tool) do
        nil ->
          []

        fields ->
          given
          |> Map.keys()
          |> Enum.reject(&(&1 in Enum.map(fields, fn {name, _, _} -> to_string(name) end)))
          |> Enum.sort()
      end
    end

    defp fields(tool) do
      case Enum.find(Noun.modules(), &(Noun.of(&1).name == tool)) do
        nil -> nil
        verbs -> Noun.of(verbs).fields
      end
    end

    defp takes(tool) do
      case fields(tool) do
        nil -> "?"
        fields -> keys(Map.new(fields, fn {name, type, _} -> {name, type} end))
      end
    end

    # the keys of `map`, in order, a list of maps among its values as the keys of its first
    defp keys(map) do
      map
      |> Enum.sort_by(fn {key, _} -> to_string(key) end)
      |> Enum.map_join(", ", fn
        {key, {:list, %{} = of}} -> "#{key} [{#{keys(of)}}]"
        {key, [%{} = of | _]} -> "#{key} [{#{keys(of)}}]"
        {key, _} -> to_string(key)
      end)
    end
  end

  defmodule Menard.MCP.Keeper do
    @moduledoc """
    Keeps a stdio server's session there. Anubis ends a session (idle past its timeout, or crashed)
    and starts no other, and a stdio client initializes once: every call after went unanswered,
    each hook to its timeout. When the session ends, the keeper starts it again from the spec the
    server's supervisor had for it, initialized without the client's handshake.
    """
    use GenServer

    require Logger

    alias Anubis.Server.Registry
    alias Anubis.Server.Session

    @doc "Started once `server` is up, under a supervisor: it reads the session's spec while the session lives."
    @spec start_link(module()) :: GenServer.on_start()
    def start_link(server), do: GenServer.start_link(__MODULE__, server)

    @impl true
    def init(server) do
      supervisor = Registry.supervisor_name(server)
      # a temporary child's spec goes with it: read now, while it is there
      {:ok, spec} = :supervisor.get_childspec(supervisor, Session)
      {:ok, watch(%{session: Registry.stdio_session_name(server), supervisor: supervisor, spec: spec})}
    end

    @impl true
    def handle_info({:DOWN, ref, :process, _pid, reason}, %{ref: ref} = state) do
      with {:ok, _pid} <- Supervisor.start_child(state.supervisor, state.spec),
           :ok <- Session.auto_initialize(state.session) do
        Logger.warning("menard: the MCP session ended (#{inspect(reason)}) and was started again")
        {:noreply, watch(state)}
      else
        # the server itself is stopping, its client gone: nothing to keep
        _ -> {:stop, :normal, state}
      end
    catch
      :exit, _ -> {:stop, :normal, state}
    end

    def handle_info(_other, state), do: {:noreply, state}

    defp watch(state), do: Map.put(state, :ref, Process.monitor(state.session))
  end

  defmodule Menard.MCP.Socket do
    @moduledoc """
    An MCP session over a door connection (`Menard.Door`, its verbs `mcp` and `hooks`):
    `bin/menard mcp` and `mcp --hooks` relay the harness's stdio here, so one VM serves every
    session of its user and install, each connection a session of its own, and a hook waits on no
    verb.

    The connection's hello is its client session's env (`Menard.session_env/1`), handed to every
    call. The session is started again when it ends (idle past its timeout, or crashed), already
    initialized, as `Menard.MCP.Keeper` does over stdio, since the client never initializes twice.
    """
    use GenServer

    alias Anubis.MCP.Message
    alias Anubis.Server.Registry
    alias Anubis.Server.Session
    alias Anubis.Server.Transport.Session, as: Dispatch
    alias Anubis.Server.Transport.STDIO
    alias Menard.MCP.Reply

    require Logger
    require Message

    @connections Menard.MCP.Connections

    @doc """
    Serve a session of `server` on `socket` for the client session whose env is `env`, `buffered`
    the bytes already read past the door's header; returns when the connection ends.
    """
    @spec serve(:gen_tcp.socket(), module(), %{String.t() => String.t()}, binary()) :: :ok
    def serve(socket, server, env, buffered) do
      started!(Task.Supervisor, name: Registry.task_supervisor_name(server))
      started!(Elixir.Registry, keys: :unique, name: @connections)
      {:ok, pid} = GenServer.start(__MODULE__, {server, env, buffered})
      ref = Process.monitor(pid)
      :ok = :gen_tcp.controlling_process(socket, pid)
      GenServer.cast(pid, {:socket, socket})

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      end
    end

    @doc "How many connections this VM serves now."
    @spec count() :: non_neg_integer()
    def count do
      if Process.whereis(@connections),
        do: Elixir.Registry.count_select(@connections, [{{{:conn, :_}, :_, :_}, [], [true]}]),
        else: 0
    end

    @doc """
    Whether client session `id`, or the harness whose pid is `id`, has a connection to `server`
    whose session takes calls.
    """
    @spec alive?(module(), String.t()) :: boolean()
    def alive?(server, id) do
      Process.whereis(@connections) != nil and
        @connections
        |> Elixir.Registry.select([{{{:conn, :_}, :"$1", {server, :"$2"}}, [], [{{:"$1", :"$2"}}]}])
        |> Enum.any?(fn {connection, ids} -> id in ids and initialized?(connection) end)
    end

    @impl true
    def init({server, env, buffered}) do
      Process.flag(:trap_exit, true)

      {:ok, _} =
        Elixir.Registry.register(@connections, {:conn, make_ref()}, {server, Menard.Door.session_keys(env)})

      state = %{server: server, env: env, socket: nil, buffer: buffered, session: nil}
      {:ok, %{state | session: session(server, false)}}
    end

    @impl true
    def handle_cast({:socket, socket}, state) do
      :ok = :inet.setopts(socket, active: :once)
      {:noreply, lines(%{state | socket: socket}, "")}
    end

    def handle_cast(:shutdown, state), do: {:stop, :normal, state}

    # Anubis's Session takes no transport but its own: it is told this one is STDIO, whose
    # send_message/3 is this call
    @impl true
    def handle_call({:send, message}, _from, state), do: {:reply, :gen_tcp.send(state.socket, message), state}
    def handle_call(:session, _from, state), do: {:reply, state.session, state}

    @impl true
    def handle_info({:tcp, socket, data}, state) do
      :ok = :inet.setopts(socket, active: :once)
      {:noreply, lines(state, data)}
    end

    def handle_info({:tcp_closed, _socket}, state), do: {:stop, :normal, state}
    def handle_info({:tcp_error, _socket, _reason}, state), do: {:stop, :normal, state}

    def handle_info({:EXIT, pid, reason}, %{session: pid} = state) do
      Logger.warning("menard: the MCP session ended (#{inspect(reason)}) and was started again")
      {:noreply, %{state | session: session(state.server, true)}}
    end

    def handle_info(_message, state), do: {:noreply, state}

    # the session is linked, and this process traps exits: it would outlive the connection
    @impl true
    def terminate(_reason, state) do
      if is_pid(state.session), do: Process.exit(state.session, :kill)
    end

    defp started!(module, opts) do
      case Supervisor.start_child(Menard.Supervisor, Supervisor.child_spec({module, opts}, id: opts[:name])) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
      end
    end

    defp initialized?(connection) do
      %{initialized: true} = :sys.get_state(GenServer.call(connection, :session, 1_000), 1_000)
      true
    catch
      _, _ -> false
    end

    defp session(server, initialized) do
      transport = Reply.transport()

      {:ok, pid} =
        Session.start_link(
          session_id: "socket",
          server_module: server,
          # a name of its own each start: the registry drops a dead one's name in its own time
          name: {:via, Elixir.Registry, {@connections, {:session, make_ref()}}},
          transport: [layer: STDIO, name: self()],
          session_idle_timeout: transport[:session_idle_timeout],
          timeout: transport[:request_timeout],
          task_supervisor: Registry.task_supervisor_name(server),
          pre_initialized: initialized
        )

      pid
    end

    defp lines(state, data) do
      case String.split(state.buffer <> data, "\n") do
        [partial] ->
          %{state | buffer: partial}

        parts ->
          {whole, [partial]} = Enum.split(parts, -1)
          Enum.each(whole, &message(&1, state))
          %{state | buffer: partial}
      end
    end

    defp message("", _state), do: :ok

    defp message(line, state) do
      with {:ok, messages} <- Message.decode(line), do: Enum.each(messages, &dispatch(&1, state))
    end

    defp dispatch(message, state) do
      context = %{
        type: :stdio,
        env: System.get_env(),
        pid: System.pid(),
        assigns: %{menard_session: state.env}
      }

      if Message.is_notification(message) do
        Dispatch.dispatch_notification(state.session, message, context)
      else
        with {:ok, response} when is_binary(response) <-
               Dispatch.dispatch_request(state.session, message, context,
                 timeout: Reply.transport()[:request_timeout]
               ),
             do: :gen_tcp.send(state.socket, response <> "\n")
      end
    catch
      :exit, _ -> :ok
    end
  end

  defmodule Menard.MCP.Hooks do
    @moduledoc """
    The hooks' own server, its one tool `hook`: a session of its own in the session's MCP server's
    VM, through `bin/menard mcp --hooks`'s relay (`Menard.MCP.Socket`), or that command's own VM
    when there is no MCP server to relay into. A session takes one call at a time, and in the
    verbs' it would hold every hook behind a `run check`, to the hooks' timeout. Apart, a hook
    waits on no verb.
    """
    use Anubis.Server,
      name: "menard-hooks",
      version: Mix.Project.config()[:version],
      capabilities: [:tools],
      instructions: "menard's hooks, called by the harness, not by an agent."

    component(Menard.MCP.Hook, name: "hook")
  end
end
