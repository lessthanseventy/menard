defmodule Mix.Tasks.Menard.Mcp do
  @shortdoc "Serve Menard over stdio as an MCP server (for Claude Code / a bare pi)"
  @moduledoc """
  `mix menard.mcp` — the standalone door: the same verbs as `mix menard.*`, over stdio, every
  path scoped to `MENARD_ROOT` (else the caller's directory). Register once:

      claude mcp add menard -- mise run menard -- mcp
  """
  use Mix.Task

  alias Menard.MCP.Reply
  alias Menard.MCP.Socket
  alias Mix.Shell

  # anubis_mcp is optional: a library host has no Registry, nor the Menard.MCP modules built on it,
  # and never reaches the calls
  @compile {:no_warn_undefined,
            [Anubis.Server.Registry, Menard.MCP, Menard.MCP.Keeper, Menard.MCP.Reply, Menard.MCP.Socket]}

  @impl true
  def run(["--shared", key]) do
    start!()
    Mix.shell(Shell.Process)

    with {:error, reason} <- Menard.Door.open(key: "vm-" <> key) do
      IO.puts(:stderr, "menard: no door for the shared VM: #{inspect(reason)}")
      System.halt(1)
    end

    Reply.loaded!()

    {:ok, _} =
      System.trap_signal(:sigterm, fn ->
        Menard.Door.close()
        System.halt(0)
      end)

    idle = String.to_integer(System.get_env("MENARD_VM_IDLE_MS") || "600000")
    idle(idle, System.monotonic_time(:millisecond))
  end

  def run(argv) do
    # `--hooks`: the hooks' own server, so no hook waits on a verb (Menard.MCP.Hooks)
    server = if "--hooks" in argv, do: Menard.MCP.Hooks, else: Menard.MCP

    start!()
    {:ok, _} = Supervisor.start_child(Menard.Supervisor, {server, Reply.transport()})
    # a session that ends is started again: its client never initializes a second time
    {:ok, _} =
      Supervisor.start_child(Menard.Supervisor, %{
        id: Menard.MCP.Keeper,
        start: {Menard.MCP.Keeper, :start_link, [server]},
        restart: :transient
      })

    # the launcher's verbs and the hooks' relay, served here with the formatters warm (Menard.Door): a
    # task's prints are messages to the process that ran it, never this server's stdout, the MCP channel
    Mix.shell(Shell.Process)

    with {:error, reason} <- Menard.Door.open() do
      require Logger
      Logger.warning("menard: no door, verbs run in their own VM: #{inspect(reason)}")
    end

    # what it runs is current now: a call compiles first only once menard's source is newer
    Reply.loaded!()
    # started now, so its index is built by the first `find` that asks it
    if server == Menard.MCP, do: Menard.Lsp.warm(Menard.MCP.root())

    # The transport stops when the client closes stdin, and the VM goes with it: kept alive, the
    # server of a client that died without killing it lingers for good.
    ref = Process.monitor(Anubis.Server.Registry.transport_name(server, :stdio))

    # the default SIGTERM stops every application in turn, past the harness's wait before SIGKILL
    {:ok, _} =
      System.trap_signal(:sigterm, fn ->
        Menard.Door.close()
        System.halt(0)
      end)

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} ->
        Menard.Door.close()
        System.halt(0)
    end
  end

  defp start! do
    Code.ensure_loaded?(Menard.MCP) ||
      Mix.raise(
        ~s(the MCP door needs the optional anubis_mcp: add {:anubis_mcp, "~> 2.0"} to your deps, ) <>
          "then `mix deps.compile menard --force` if menard was built without it"
      )

    # `--frozen` runs outside any mix project, where app.start dies; the line below starts menard
    if Mix.Project.get(), do: Mix.Task.run("app.start", ["--no-compile"])
    # a host takes menard `runtime: false`, and app.start leaves it (and anubis) stopped
    {:ok, _} = Application.ensure_all_started(:menard)
    logs_to_stderr()
  end

  # the shared VM ends once no session has been connected for `ms`; the next relay starts another
  defp idle(ms, since) do
    Process.sleep(min(ms, 5_000))
    now = System.monotonic_time(:millisecond)

    cond do
      Socket.count() > 0 ->
        idle(ms, now)

      now - since >= ms ->
        Menard.Door.close()
        System.halt(0)

      true ->
        idle(ms, since)
    end
  end

  # STDOUT IS THE PROTOCOL CHANNEL: a stdio server writes nothing there that is not an MCP message,
  # and Elixir logs to stdout by default. Set up here, not in config/, which a host that takes menard
  # as a dep never loads. Quiet unless MENARD_LOG_LEVEL (one of Logger's levels) asks: the transport
  # logs every frame at :debug, and an unknown level falls back to :warning rather than crashing.
  # The filters are said: OTP 29 gives a handler named :default its otp/sasl-only ones, which drop
  # every Elixir log.
  defp logs_to_stderr do
    _ = :logger.remove_handler(:default)

    :ok =
      :logger.add_handler(:default, :logger_std_h, %{
        config: %{type: :standard_error},
        filters: [],
        filter_default: :log,
        formatter: Logger.default_formatter()
      })

    name = System.get_env("MENARD_LOG_LEVEL")
    levels = [:emergency, :alert, :critical, :error, :warning, :notice, :info, :debug]
    Logger.configure(level: Enum.find(levels, :warning, &(Atom.to_string(&1) == name)))
  end
end
