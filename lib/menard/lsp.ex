defmodule Menard.Lsp do
  @moduledoc """
  A project's language server, kept warm: `bin/lsp` (expert unless `MENARD_LSP` names another)
  behind a port, one per project, started by `warm/1` (or by the first `references/5` after it
  stopped) and gone after ten idle minutes, or with menard. What a verb gets from it is what the
  AST cannot see: who calls a function through an `import`, a `defdelegate`, a `use` or an `apply`.

  Only a long-lived door warms one (the MCP server, for its root): a server takes seconds to start
  and index, which a one-shot CLI call would pay and throw away. A verb only asks, and never waits
  on a server that is not ready: it answers from the AST alone and says so.

  Ready is generic LSP, not one server's log lines: the server has reported work-done progress,
  and none is still running; one that has reported none at all is taken as ready after 15s. Until
  its index is built a server answers `null` or a short list, which read as "no callers".
  """
  use GenServer, restart: :temporary

  @idle 10 * 60_000

  @type location :: %{file: String.t(), line: pos_integer(), column: pos_integer()}

  # Settled, not only idle: expert's work is phases one after another (engine, build, index), and
  # between two (engine started at 3.9s, "Building" begun at 4.9s) none is in flight. A reference
  # asked there got the answer of a project half built.
  @settled 3_000
  @silent 15_000

  @doc "The server `bin/lsp` runs: `MENARD_LSP`, else expert."
  @spec server() :: String.t()
  def server, do: System.get_env("MENARD_LSP") || "expert"

  @doc """
  Start `project`'s server, if menard runs supervised, `project` is a mix project and none is up;
  returns at once. A directory with no mix.exs gives a server nothing to build, and it would burn
  a core finding that out.
  """
  @spec warm(String.t()) :: :ok
  def warm(project) do
    project = Path.expand(project)

    if Process.whereis(Menard.Lsp.Workers) && File.exists?(Path.join(project, "mix.exs")),
      do: DynamicSupervisor.start_child(Menard.Lsp.Workers, {__MODULE__, project})

    :ok
  end

  @doc """
  Where the function whose name is at `line`:`column` (1-based) of `file` is referred to, its
  definition left out: `{:ok, locations}`, `:warming` while the server starts or indexes (or did
  not answer within `ms`; a server stopped idle is started by this very ask), `:missing` when the
  server is not installed, or `:off` where menard keeps no server (the CLI, a directory with no
  mix.exs).
  """
  @spec references(String.t(), String.t(), pos_integer(), pos_integer(), pos_integer()) ::
          {:ok, [location()]} | :warming | :missing | :off
  def references(project, file, line, column, ms) do
    # no registry where menard runs unsupervised (the CLI, a library host)
    with registry when is_pid(registry) <- Process.whereis(Menard.Lsp.Registry),
         [{pid, _}] <- Registry.lookup(Menard.Lsp.Registry, Path.expand(project)) do
      GenServer.call(pid, {:references, file, line, column, ms}, ms + 1_000)
    else
      _ -> start_on_ask(project)
    end
  catch
    # stopped idle between the lookup and the call, or a call past its deadline
    :exit, _ -> :off
  end

  @doc """
  The protocol's `character` for a 1-based `column` of `text`: a 0-based count of UTF-16 units,
  where a column counts characters, so one past an emoji is two further on.
  """
  @spec character(String.t(), pos_integer()) :: non_neg_integer()
  def character(text, column) do
    units = :unicode.characters_to_binary(String.slice(text, 0, column - 1), :utf8, :utf16)
    div(byte_size(units), 2)
  end

  @doc "The 1-based column of `text` at the protocol's `character`: `character/2` back."
  @spec column(String.t(), non_neg_integer()) :: pos_integer()
  def column(text, character) do
    units = :unicode.characters_to_binary(text, :utf8, :utf16)
    before = binary_part(units, 0, min(character * 2, byte_size(units)))
    String.length(:unicode.characters_to_binary(before, :utf16, :utf8)) + 1
  end

  @doc false
  def start_link(project),
    do: GenServer.start_link(__MODULE__, project, name: {:via, Registry, {Menard.Lsp.Registry, project}})

  @impl true
  def init(project) do
    Process.flag(:trap_exit, true)
    lsp = Path.join(Path.dirname(Menard.bin()), "lsp")

    # the server's stderr is its own business: menard's is only refusals and real errors
    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        args: ["-c", ~s(exec "$0" 2>/dev/null), lsp],
        cd: project
      ])

    state = %{
      project: project,
      port: port,
      buffer: "",
      next: 1,
      pending: %{},
      progress: MapSet.new(),
      seen: false,
      started: System.monotonic_time(:millisecond),
      quiet_since: nil
    }

    uri = uri(project)

    state =
      send_request(state, "initialize", %{
        processId: String.to_integer(System.pid()),
        rootUri: uri,
        workspaceFolders: [%{uri: uri, name: Path.basename(project)}],
        capabilities: %{window: %{workDoneProgress: true}}
      })

    {:ok, state, @idle}
  end

  @impl true
  def handle_call({:references, file, line, column, ms}, from, state) do
    if ready?(state) do
      state =
        send_request(state, "textDocument/references", %{
          textDocument: %{uri: uri(file)},
          position: %{line: line - 1, character: character(line_of(file, line), column)},
          context: %{includeDeclaration: false}
        })

      id = state.next - 1
      Process.send_after(self(), {:deadline, id}, ms)
      {:noreply, put_in(state.pending[id], from), @idle}
    else
      {:reply, :warming, state, @idle}
    end
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state),
    do: {:noreply, frames(%{state | buffer: state.buffer <> data}), @idle}

  def handle_info({port, {:exit_status, status}}, %{port: port} = state),
    do: {:stop, {:shutdown, {:exit_status, status}}, state}

  def handle_info({:deadline, id}, state) do
    {from, pending} = Map.pop(state.pending, id)
    if from, do: GenServer.reply(from, :warming)
    {:noreply, %{state | pending: pending}, @idle}
  end

  def handle_info(:timeout, state), do: {:stop, :normal, state}
  def handle_info(_other, state), do: {:noreply, state, @idle}

  # stdin closed is the server's cue to stop, and its engine with it
  @impl true
  def terminate(_reason, state), do: if(Port.info(state.port), do: Port.close(state.port))

  # A server that reports no progress at all is taken as ready once it has had @silent to start
  defp ready?(%{seen: false} = state),
    do: System.monotonic_time(:millisecond) - state.started >= silent_ms()

  defp ready?(state) do
    MapSet.size(state.progress) == 0 and state.quiet_since != nil and
      System.monotonic_time(:millisecond) - state.quiet_since >= @settled
  end

  defp silent_ms, do: Application.get_env(:menard, :lsp_silent_ms, @silent)

  defp frames(state) do
    with [head, rest] <- :binary.split(state.buffer, "\r\n\r\n"),
         [_, n] <- Regex.run(~r/Content-Length: (\d+)/i, head),
         n = String.to_integer(n),
         <<body::binary-size(^n), more::binary>> <- rest do
      frames(handle(JSON.decode!(body), %{state | buffer: more}))
    else
      _ -> state
    end
  end

  # the answer to initialize, always the first request
  defp handle(%{"id" => 1} = msg, state) when not is_map_key(msg, "method"),
    do: notify(state, "initialized", %{})

  # a response to a references request, unless its deadline answered first
  defp handle(%{"id" => id} = msg, state) when not is_map_key(msg, "method") do
    {from, pending} = Map.pop(state.pending, id)
    if from, do: GenServer.reply(from, locations(msg["result"]))
    %{state | pending: pending}
  end

  defp handle(%{"method" => "$/progress", "params" => %{"token" => token, "value" => value}}, state) do
    case value["kind"] do
      "begin" -> %{state | seen: true, progress: MapSet.put(state.progress, token), quiet_since: nil}
      "end" -> quiet(%{state | progress: MapSet.delete(state.progress, token)})
      _ -> state
    end
  end

  # every request the server makes (registerCapability, workDoneProgress/create) is answered
  # `null`: an error makes expert stop answering for good
  defp handle(%{"id" => id, "method" => _}, state), do: reply(state, id)
  defp handle(_notification, state), do: state

  defp quiet(%{progress: progress} = state) do
    if MapSet.size(progress) == 0,
      do: %{state | quiet_since: System.monotonic_time(:millisecond)},
      else: state
  end

  defp line_of(file, line) do
    case File.read(file) do
      {:ok, text} -> text |> String.split("\n") |> Enum.at(line - 1, "")
      {:error, _} -> ""
    end
  end

  # a space or a `#` in a path is no part of a URI as written
  defp uri(path), do: "file://" <> URI.encode(path)

  # null is the server not ready, not "none"
  defp locations(nil), do: :warming

  defp locations(list) do
    locations =
      for %{"uri" => "file://" <> file, "range" => %{"start" => %{"line" => l, "character" => c}}} <- list,
          file = URI.decode(file),
          do: %{file: file, line: l + 1, column: column(line_of(file, l + 1), c)}

    {:ok, locations}
  end

  defp send_request(state, method, params) do
    write(state, %{jsonrpc: "2.0", id: state.next, method: method, params: params})
    %{state | next: state.next + 1}
  end

  defp notify(state, method, params) do
    write(state, %{jsonrpc: "2.0", method: method, params: params})
    state
  end

  defp reply(state, id) do
    write(state, %{jsonrpc: "2.0", id: id, result: nil})
    state
  end

  defp write(state, msg) do
    body = JSON.encode!(msg)
    Port.command(state.port, "Content-Length: #{byte_size(body)}\r\n\r\n" <> body)
  end

  # a server that stopped idle is not an answer of "none": it is started, and the ask says so
  defp start_on_ask(project) do
    cond do
      not (is_pid(Process.whereis(Menard.Lsp.Workers)) and File.exists?(Path.join(project, "mix.exs"))) ->
        :off

      not installed?() ->
        :missing

      true ->
        with :ok <- warm(project), do: :warming
    end
  end

  defp installed? do
    case server() do
      name when name in ["expert", "elixir-ls"] ->
        System.find_executable(name) != nil

      # bin/lsp runs a path only if it is executable (`-x`), and exits 2 on any other
      path ->
        match?({:ok, %{type: :regular, mode: mode}} when Bitwise.band(mode, 0o111) != 0, File.stat(path))
    end
  end
end
