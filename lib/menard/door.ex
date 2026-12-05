defmodule Menard.Door do
  @moduledoc """
  The launcher's way into the running menard VM, so a CLI verb boots no VM, and the MCP and hooks
  relays' (`mcp`, `hooks`, `Menard.MCP.Socket`), so every session of a user and install shares one VM.

  Every `bin/menard VERB` started a VM of its own: mise and mix, menard's compile check, then the
  host formatter's VM. Idle that is 1.4 s, and far more under load, where the MCP door's `edit`,
  warm, takes 1 s. The shared VM runs with the formatters warm, so it listens on a port of localhost's and
  leaves the port, its checkout's root, the token and its OS pid in
  `$TMPDIR/menard-UID/menard-door-vm-KEY`, KEY a checksum of the install and the machine-level env,
  and a `menard-door-SESSION` for each session connected through it (`CLAUDE_CODE_SESSION_ID`, which
  the harness gives its servers and its shells alike). A session whose relay found no VM runs a
  server of its own, with a door keyed the same way. `bin/menard` looks for the session's file, then
  walks up its ancestors, then takes the shared VM's, and sends the verb there over bash's
  `/dev/tcp`: no VM of its own.

  The door says `menard LF` to whoever connects, so a launcher knows in seconds that a server is
  there to answer. The request: `TOKEN NUL CWD NUL VERB NUL N NUL ARG1 NUL … ARGN NUL LEN NUL`, then
  LEN bytes of stdin. The reply: `STDOUT NUL STDERR NUL STATUS LF`. A door that does not answer (a
  stale file, a server gone or wedged) costs the launcher one try, and it runs the verb itself as
  before.

  The door writes files and runs code as the session's user, on a port any local process can reach:
  TOKEN is the third line of the door file, which only its user can read, and a request without it
  is closed unanswered.

  `version` goes through the door too: the shell's `menard` is the install the session started
  with, and only the server knows which it runs now.

  The launcher keeps `run` to itself (minutes of mix would hold the server), `hook` and the
  trivial verbs, and every verb from inside menard's own checkout, where the running server is the
  installed plugin's build and `--frozen` means the working tree's.

  The verb runs in a process of its own with a `StringIO` for its group leader: what it reads as
  stdin is the request's, and what it prints lands there, never on the server's stdout, which is the
  MCP channel. `Mix.shell/0` is `Mix.Shell.Process` in the server, so a task's `info` and
  `error` are messages to that process, and the caller's directory rides its dictionary
  (`Menard.caller_dir/0`).
  """
  use GenServer

  alias Menard.MCP.Hooks
  alias Menard.MCP.Socket
  alias Menard.Run.Queue

  # anubis_mcp is optional: a host without it has no hooks server, and `alive` answers 1 there
  @compile {:no_warn_undefined, [Anubis.Server.Registry, Menard.MCP.Hooks, Menard.MCP.Socket]}

  # the launcher's own, and no door's: minutes of mix, the harness's plumbing
  @kept ~w(run hook guard)
  # a connection that is an MCP session for as long as it stays open, and the server it serves
  @servers %{"mcp" => Menard.MCP, "hooks" => Hooks}
  # a request is a verb's arguments and a file's worth of stdin
  @most 64 * 1024 * 1024
  # connections served at once (a further one is closed unanswered, and the launcher runs its verb
  # itself), and the longest a verb may run
  @connections 32
  @verb_limit 15 * 60 * 1000

  @doc "Listen for the launcher, under `Menard.Supervisor`; `key:` and `dir:` for a test's own."
  @spec open(keyword()) :: Supervisor.on_start_child()
  def open(opts \\ []), do: Supervisor.start_child(Menard.Supervisor, {__MODULE__, opts})

  @doc """
  What a relay's client session is found by: its id, and its harness's pid, which outlives an id
  that changed (`/clear`).
  """
  @spec session_keys(%{String.t() => String.t()}) :: [String.t()]
  def session_keys(env), do: [env["CLAUDE_CODE_SESSION_ID"], env["MENARD_HARNESS_PID"]] -- [nil]

  @doc "The user's own directory for door files under `tmp`, which `bin/menard` finds the same way."
  @spec dir(Path.t()) :: Path.t()
  def dir(tmp), do: Path.join(tmp, "menard-#{uid()}")

  @doc "Stop listening and remove the door file."
  @spec close() :: :ok
  def close do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.stop(pid)
    end
  end

  @doc "How many requests this door (by default the VM's own) has answered."
  @spec served(GenServer.server()) :: non_neg_integer()
  def served(door \\ __MODULE__), do: GenServer.call(door, :served)

  @doc "Start the door, registered as `name:` (this module by default); what `open/1` has the supervisor call."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    {:ok, listen} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    # under the session's id, and the harness's pid: a session's id changes (`/clear`) under a
    # server that keeps the one it was started with, and the launcher then finds it by its ancestors
    keys =
      List.wrap(opts[:key] || Enum.uniq([System.get_env("CLAUDE_CODE_SESSION_ID"), parent_pid()] -- [nil]))

    dir = opts[:dir] || dir(System.tmp_dir!())

    private!(dir)
    files = for key <- keys, do: Path.join(dir, "menard-door-#{key}")
    sweep(dir)
    # the checkout this server runs from (bin/menard starts it there): a launcher of another build
    # leaves the door alone
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    # and the VM's pid, the one to stop
    content = "#{port}\n#{File.cwd!()}\n#{token}\n#{System.pid()}\n"
    for file <- files, do: write_file(file, content)

    door = self()

    limits = %{
      token: token,
      active: :counters.new(1, []),
      max: opts[:max] || @connections,
      timeout: opts[:timeout] || @verb_limit,
      early: opts[:early] || Queue.early()
    }

    {:ok, _} = Task.start_link(fn -> accept(listen, door, limits) end)
    {:ok, %{listen: listen, files: files, port: port, served: 0, dir: dir, content: content}}
  end

  @impl true
  def handle_call(:served, _from, state), do: {:reply, state.served, state}

  # a client session's own file, which its hooks find it by (hooks/server-up.sh), however many
  # VMs its user runs; it goes with the door
  def handle_call({:session, id}, _from, state) do
    file = Path.join(state.dir, "menard-door-#{id}")

    if file in state.files or not (id =~ ~r/\A[\w-]+\z/) do
      {:reply, :ok, state}
    else
      write_file(file, state.content)
      {:reply, :ok, %{state | files: [file | state.files]}}
    end
  end

  @impl true
  def handle_cast(:served, state), do: {:noreply, %{state | served: state.served + 1}}

  @impl true
  def handle_info(_message, state), do: {:noreply, state}

  # the file goes only while it is still this door's: a server started for the same session since
  # has written its own port there
  @impl true
  def terminate(_reason, %{files: files, listen: listen, port: port}) do
    for file <- files do
      with {:ok, content} <- File.read(file),
           true <- String.starts_with?(content, "#{port}\n"),
           do: File.rm(file)
    end

    :gen_tcp.close(listen)
  end

  # the directory is the user's alone before any file in it exists, so no file is readable by
  # another user at any moment; one that is another user's (or a link) is refused
  defp private!(dir) do
    File.mkdir_p!(dir)
    uid = uid()
    %{type: :directory, uid: ^uid} = File.lstat!(dir)
    File.chmod!(dir, 0o700)
  end

  defp uid, do: "id" |> System.cmd(["-u"]) |> elem(0) |> String.trim() |> String.to_integer()

  # created by this call alone (O_EXCL does not follow a link planted at the path)
  defp write_file(file, content) do
    File.rm(file)
    {:ok, io} = File.open(file, [:write, :exclusive])
    File.chmod!(file, 0o600)
    IO.binwrite(io, content)
    File.close(io)
  end

  # A server that is killed removes nothing, and its file holds a token: the files here whose port
  # nothing listens at go. One that cannot be read is another user's, and stays.
  defp sweep(dir) do
    for file <- Path.wildcard(Path.join(dir, "menard-door-*")),
        File.regular?(file),
        {:ok, content} <- [File.read(file)],
        {port, _rest} <- [Integer.parse(content)],
        not listening?(port),
        do: File.rm(file)
  end

  defp listening?(port) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 500) do
      {:ok, socket} -> :gen_tcp.close(socket) == :ok
      {:error, _refused} -> false
    end
  end

  # `alive SESSION`: 0 while that session's hooks connection takes calls, else as a server of one
  # session's own over stdio answers
  defp alive([id]) do
    if Code.ensure_loaded?(Socket) and Socket.alive?(Hooks, id), do: 0, else: alive([])
  end

  # `alive`: 0 while the hooks' MCP session takes calls. One that ended is never initialized again by
  # its client, so every hook after it goes unanswered while this port still answers
  defp alive(_none) do
    with true <- Code.ensure_loaded?(Anubis.Server.Registry),
         pid when is_pid(pid) <-
           GenServer.whereis(Anubis.Server.Registry.stdio_session_name(Hooks)),
         %{initialized: true} <- :sys.get_state(pid, 1_000) do
      0
    else
      _ -> 1
    end
  catch
    :exit, _ -> 1
  end

  # the harness that started this server: Linux's /proc, else ps
  defp parent_pid do
    case File.read("/proc/self/stat") do
      {:ok, stat} -> stat |> String.replace(~r/^.*\) /, "") |> String.split() |> Enum.at(1)
      _ -> System.cmd("ps", ["-o", "ppid=", "-p", System.pid()]) |> elem(0) |> String.trim()
    end
  end

  defp accept(listen, door, limits) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        admit(socket, door, limits)
        accept(listen, door, limits)

      {:error, :closed} ->
        :ok

      # out of descriptors for now: a loop that ended here left a port that took connections and
      # answered none
      {:error, _other} ->
        Process.sleep(200)
        accept(listen, door, limits)
    end
  end

  defp admit(socket, door, limits) do
    if :counters.get(limits.active, 1) >= limits.max do
      :gen_tcp.close(socket)
    else
      :counters.add(limits.active, 1, 1)
      pid = spawn(fn -> receive(do: (:go -> counted(socket, door, limits))) end)
      :ok = :gen_tcp.controlling_process(socket, pid)
      send(pid, :go)
    end
  end

  defp counted(socket, door, limits) do
    serve(socket, door, limits)
  after
    :counters.sub(limits.active, 1, 1)
  end

  defp serve(socket, door, %{token: token} = limits) do
    :gen_tcp.send(socket, "menard\n")

    with {:ok, request} <- request(socket, "", System.monotonic_time(:millisecond) + 30_000),
         true <- byte_size(request.token) == byte_size(token) and :crypto.hash_equals(request.token, token),
         true <- request.verb not in @kept do
      answer(socket, request, door, limits)
    end

    :gen_tcp.close(socket)
  end

  # A relay's connection, its args the client session's env as NAME=VALUE: one of the many it
  # holds, not a verb that runs, so it is not counted against the door's cap
  defp answer(socket, %{verb: verb} = request, door, limits) when is_map_key(@servers, verb) do
    env = Map.new(request.args, &List.to_tuple(String.split(&1, "=", parts: 2)))
    for key <- session_keys(env), do: GenServer.call(door, {:session, key})
    if verb == "mcp" and env["MENARD_ROOT"], do: Menard.Lsp.warm(env["MENARD_ROOT"])
    :counters.sub(limits.active, 1, 1)

    try do
      if Code.ensure_loaded?(Socket), do: Socket.serve(socket, @servers[verb], env, request.rest)
    after
      :counters.add(limits.active, 1, 1)
    end
  end

  defp answer(socket, request, door, limits) do
    {out, err, status} =
      if request.verb == "alive", do: {"", "", alive(request.args)}, else: run_within(request, limits)

    :gen_tcp.send(socket, [out, 0, err, 0, Integer.to_string(status), "\n"])
    GenServer.cast(door, :served)
  end

  # whole within 30 s of the connection and under @most, however it is sent
  defp request(socket, buffer, deadline) do
    left = deadline - System.monotonic_time(:millisecond)

    case parse(buffer) do
      {:ok, request} ->
        {:ok, request}

      :more when left <= 0 or byte_size(buffer) > @most ->
        {:error, :refused}

      :more ->
        case :gen_tcp.recv(socket, 0, left) do
          {:ok, data} -> request(socket, buffer <> data, deadline)
          {:error, _} = error -> error
        end
    end
  end

  # the header is whole once its last field, the stdin's length, has its NUL; then the stdin itself
  defp parse(buffer) do
    parts = String.split(buffer, <<0>>)

    with [_token, _cwd, _verb, n | _] when length(parts) > 4 <- parts,
         {n, ""} <- Integer.parse(n),
         true <- length(parts) > n + 5,
         {[token, cwd, verb, _n | args] = header, [len | _]} <- Enum.split(parts, n + 4),
         {len, ""} <- Integer.parse(len) do
      skip = Enum.sum(Enum.map(header, &byte_size/1)) + byte_size(Integer.to_string(len)) + n + 5
      stdin = binary_part(buffer, skip, byte_size(buffer) - skip)

      if byte_size(stdin) >= len do
        rest = binary_part(stdin, len, byte_size(stdin) - len)

        {:ok,
         %{token: token, cwd: cwd, verb: verb, args: args, stdin: binary_part(stdin, 0, len), rest: rest}}
      else
        :more
      end
    else
      _ -> :more
    end
  end

  # A verb past its limit is killed and answered with an error. One still running after `early`, in a
  # ticket's worktree, is answered `queued` at once and goes on in its own process, which closes its
  # run at babylon with what it says; the caller's shell tool would have given up on it. The verb's
  # process is watched by one of its own, so the answer is decided in one place: `done` or `handed`.
  defp run_within(request, %{timeout: timeout, early: early}) do
    early = if "--wait" in request.args, do: :infinity, else: early
    ref = make_ref()
    me = self()
    watcher = spawn(fn -> watch(request, timeout, early, me, ref) end)

    receive do
      {^ref, :done, reply} -> reply
    after
      early ->
        send(watcher, {ref, :hand_over})

        receive do
          {^ref, _answer, reply} -> reply
        end
    end
  end

  defp watch(request, timeout, early, parent, ref) do
    {pid, mon} = spawn_monitor(fn -> exit({:ran, Menard.Calls.run(fn -> run(request) end)}) end)

    receive do
      {:DOWN, ^mon, :process, ^pid, reason} -> send(parent, {ref, :done, ended(reason)})
      {^ref, :hand_over} -> watch_on(request, {pid, mon}, timeout, early, {parent, ref})
    after
      timeout -> send(parent, {ref, :done, stopped(pid, timeout)})
    end
  end

  defp watch_on(request, {pid, mon}, timeout, early, {parent, ref}) do
    case Queue.hand_over(request.cwd, false, what: what(request)) do
      {:ok, handed} ->
        queued = Queue.handed_reply(handed, pid)
        send(parent, {ref, :handed, {JSON.encode!(queued) <> "\n", "", 0}})
        Queue.close(handed, closing(await(pid, mon, timeout, early)))

      :none ->
        send(parent, {ref, :done, await(pid, mon, timeout, early)})
    end
  end

  # two edits that differ only in their stdin are two commands, not one replacing the other
  defp what(%{verb: verb, args: args, stdin: ""}), do: Enum.join([verb | args], " ")

  defp what(%{stdin: stdin} = request) do
    hash = :sha256 |> :crypto.hash(stdin) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    what(%{request | stdin: ""}) <> " <stdin #{hash}>"
  end

  defp await(pid, mon, timeout, early) do
    receive do
      {:DOWN, ^mon, :process, ^pid, reason} -> ended(reason)
    after
      max(timeout - early, 0) -> stopped(pid, timeout)
    end
  end

  defp ended({:ran, reply}), do: reply
  defp ended(reason), do: {"", "** (exit) #{inspect(reason)}\n", 1}

  defp stopped(pid, timeout) do
    leader = Process.info(pid, :group_leader)
    Process.exit(pid, :kill)
    # the verb's StringIO is not linked to it, and holds the request's stdin
    with {:group_leader, io} <- leader,
         true <- io != Process.group_leader(),
         do: StringIO.close(io)

    {"", "** (Mix) the verb ran past #{div(timeout, 1000)} s and was stopped\n", 1}
  end

  # what babylon is given as the run's result: the verb's last JSON line, else what it said
  defp closing({out, err, status}) do
    case out |> String.split("\n", trim: true) |> Enum.filter(&String.starts_with?(&1, "{")) |> List.last() do
      nil ->
        JSON.encode!(%{
          ok: false,
          v: 1,
          failures: [
            %{kind: "error", message: String.trim("the verb ended with exit #{status}: #{err}#{out}")}
          ]
        })

      line ->
        line
    end
  end

  # the verb as `bin/menard`'s own VM runs it: a Mix.Error is the one line the task raised, a
  # `then` that is red exits 1, anything else is the exception, printed
  defp run(%{cwd: cwd, verb: verb, args: args, stdin: stdin}) do
    {:ok, io} = StringIO.open(stdin)
    Process.group_leader(self(), io)
    Process.put(:menard_cwd, cwd)

    status =
      try do
        Mix.Task.get!("menard." <> verb).run(args)
        0
      rescue
        e in Mix.Error ->
          Mix.shell().error("** (Mix) " <> Exception.message(e))
          1

        e ->
          Mix.shell().error(Exception.format(:error, e, __STACKTRACE__))
          1
      catch
        :exit, {:shutdown, n} when is_integer(n) ->
          n

        :exit, reason ->
          Mix.shell().error("** (exit) " <> Exception.format_exit(reason))
          1
      end

    {_unread, printed} = StringIO.contents(io)
    {infos, errors} = said([], [])
    {printed <> infos, errors, status}
  end

  defp said(infos, errors) do
    receive do
      {:mix_shell, :info, [message]} -> said([message | infos], errors)
      {:mix_shell, :error, [message]} -> said(infos, [message | errors])
    after
      0 -> {lines(infos), lines(errors)}
    end
  end

  defp lines(messages), do: messages |> Enum.reverse() |> Enum.map_join("", &(&1 <> "\n"))
end
