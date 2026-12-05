defmodule Menard.Test.DoorCase do
  @moduledoc false
  # A test's door of its own: its own directory (the TMPDIR of the bin/menard it starts) and its
  # own registered name, so tests that start one run side by side. The host project is outside
  # menard's checkout, as a host's is, since a verb from inside the checkout is never forwarded.
  use ExUnit.CaseTemplate

  alias Menard.Test.Host

  @root Path.expand("../..", __DIR__)
  @bin Path.join(@root, "bin/menard")
  @blocks "lib/a.ex\n<<<<<<< SEARCH\ndef one, do: 1\n=======\ndef one, do: 11\n>>>>>>> REPLACE\n"

  using do
    quote do
      import Menard.Test.DoorCase

      @root unquote(@root)
      @bin unquote(@bin)
    end
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "menard-door-#{System.pid()}-#{System.unique_integer([:positive])}")
    base = Path.join(dir, "tmp")
    tmp = Menard.Door.dir(base)
    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(dir) end)
    Host.mix_project(dir, :doored)
    File.write!(Path.join(dir, ".formatter.exs"), "[inputs: [\"lib/**/*.ex\"]]")
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def one, do: 1\nend\n")
    # this VM was started by bin/menard under mise: its MENARD_CWD and MISE_ORIGINAL_CWD name
    # menard's own root, which the launcher would take for the caller's directory
    env = [
      {"TMPDIR", base},
      {"MIX_ENV", "dev"},
      {"MENARD_CWD", nil},
      {"MISE_ORIGINAL_CWD", nil},
      {"PWD", nil}
    ]

    # test-only atom: one per test
    name = String.to_atom("menard_door_#{System.unique_integer([:positive])}")
    {:ok, dir: dir, tmp: tmp, env: env, name: name}
  end

  @doc "Start this test's door, keyed by this VM's pid unless `key:` says otherwise."
  def door(ctx, opts \\ []) do
    ExUnit.Callbacks.start_supervised!(
      {Menard.Door, [name: ctx.name, key: System.pid(), dir: ctx.tmp] ++ opts}
    )
  end

  def edit(dir, env) do
    System.cmd("sh", ["-c", ~s(printf '%s' "$1" | #{@bin} edit -), "sh", @blocks],
      cd: dir,
      env: env,
      stderr_to_stdout: true
    )
  end

  # a request as the launcher frames it, sent by hand
  def ask(port, fields, wait \\ 2_000) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, "menard\n"} = :gen_tcp.recv(socket, 7, 2_000)
    :ok = :gen_tcp.send(socket, Enum.map(fields, &[&1, 0]))
    reply = :gen_tcp.recv(socket, 0, wait)
    :gen_tcp.close(socket)
    reply
  end

  def door_file(ctx), do: Path.join(ctx.tmp, "menard-door-#{System.pid()}")

  def door_port_token(ctx) do
    [port, _root, token, _pid] = ctx |> door_file() |> File.read!() |> String.split("\n", trim: true)
    {String.to_integer(port), token}
  end
end
