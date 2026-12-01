defmodule Menard.Run.Lock do
  @moduledoc "One check or test run at a time in a project: the lock a run takes, waits on, and leaves."

  alias Menard.Run

  # what the MCP door gives a run (Menard.Verbs.Run): no run it started holds the lock longer
  @longest 600_000

  @doc """
  `check` run with the project's lock held, its reply given `waited` where it waited. Two runs in
  one checkout raced in its `_build` and its `tmp/`: the next waits for the one running, up to
  `run.deadline` (a run with none, the CLI's, as long as the MCP door gives a run), says on stderr
  what it waits on, and answers that it is busy past it; a lock whose holder is dead is no wait.
  """
  @spec one_at_a_time(%{dir: String.t(), deadline: integer() | nil}, (-> map())) :: map()
  def one_at_a_time(%{dir: dir} = run, check) do
    lock = lock_path(dir)
    _ = File.mkdir_p(Path.dirname(lock))

    case take(lock, run.deadline || System.monotonic_time(:millisecond) + @longest, 0) do
      # a _build this user cannot write (a sandbox, another user's checkout): said, not a crash
      {:error, reason} ->
        message =
          "cannot take the run lock #{lock}: #{:file.format_error(reason)}. Nothing ran: the run needs " <>
            "to write the project's _build"

        %{ok: false, exit: 1, failures: [%{kind: "error", message: message}]}

      {:taken, waited, watcher} ->
        try do
          reply = check.()
          if waited > 0, do: Map.put(reply, :waited, waited), else: reply
        after
          ref = Process.monitor(watcher)
          send(watcher, :release)
          receive do: ({:DOWN, ^ref, :process, _, _} -> :ok)
        end

      # the lock is its holder's: nothing is run beside it, and it is not this run's to remove
      {:busy, waited} ->
        message =
          "another run in this project (pid #{lock |> File.read() |> elem(1) |> to_string() |> String.trim()}) " <>
            "was still going after the #{waited}s this one could wait: nothing ran. Wait for it, or " <>
            "give this run longer"

        %{ok: false, exit: 124, waited: waited, failures: [%{kind: "error", message: message}]}
    end
  end

  @doc """
  `file`, a host command's output file (whose first line is its process group), given to the
  lock `dir`'s run holds: if that run is killed, the group is killed before the lock is freed.
  No lock held in `dir` is no call.
  """
  @spec track(String.t(), String.t()) :: :ok
  def track(dir, file) do
    lock = lock_path(dir)

    with {:ok, held} <- File.read(lock),
         [pid, token] <- String.split(held),
         true <- pid == System.pid(),
         watcher when is_pid(watcher) <- :global.whereis_name({Run, :check, lock, token}) do
      send(watcher, {:group, self(), file})
    end

    :ok
  end

  defp lock_path(dir), do: Path.join(dir, "_build/.menard-check.lock")

  defp take(lock, deadline, waited) do
    case File.open(lock, [:write, :exclusive]) do
      {:ok, io} ->
        # named before the pid is written, so no waiter of this VM reads the pid with no name
        token = Integer.to_string(System.unique_integer([:positive]))
        watcher = watch(lock, token)
        IO.write(io, "#{System.pid()} #{token}")
        File.close(io)
        {:taken, waited, watcher}

      {:error, :eexist} ->
        cond do
          not held?(lock) ->
            unstale(lock)
            take(lock, deadline, waited)

          System.monotonic_time(:millisecond) > deadline ->
            {:busy, waited}

          true ->
            say_waiting(lock, deadline, waited)
            Process.sleep(1_000)
            take(lock, deadline, waited + 1)
        end

      {:error, _reason} = error ->
        error
    end
  end

  # The lock goes with its holder, killed or not: the MCP server kills a call at its deadline and
  # lives on, and another VM's run read the server's live pid in the lock and waited for good. The
  # watcher is the holder's name in this VM until the lock is gone. A holder that dies leaves the
  # OS process its command started running, and the next run would race it in _build: the watcher
  # kills the groups it was given (`track/2`) before it frees the lock.
  defp watch(lock, token) do
    holder = self()

    watcher =
      spawn(fn ->
        ref = Process.monitor(holder)
        wait_for_holder(lock, holder, ref, [])
      end)

    :yes = :global.register_name({Run, :check, lock, token}, watcher)
    watcher
  end

  # Only the holder's own commands: another process's host command in the project (an edit's
  # formatter) is not the run's to kill.
  defp wait_for_holder(lock, holder, ref, files) do
    receive do
      {:group, ^holder, file} ->
        wait_for_holder(lock, holder, ref, [file | files])

      {:group, _other, _file} ->
        wait_for_holder(lock, holder, ref, files)

      :release ->
        File.rm(lock)

      {:DOWN, ^ref, :process, _, _} ->
        Enum.each(files, fn file ->
          Menard.kill_group(file)
          File.rm(file)
        end)

        File.rm(lock)
    end
  end

  defp say_waiting(lock, deadline, 0) do
    holder = lock |> File.read() |> elem(1) |> to_string() |> String.split() |> List.first()
    left = div(deadline - System.monotonic_time(:millisecond), 1000)
    line = "menard: waiting for another run in this project (pid #{holder}) to finish, up to #{left}s\n"

    # bin/menard holds the verb's stderr until it exits, and gives the stderr it was given here
    with path when is_binary(path) <- System.get_env("MENARD_NOTICE"),
         :ok <- File.write(path, line, [:append]) do
      :ok
    else
      _ -> IO.write(:stderr, line)
    end
  end

  defp say_waiting(_lock, _deadline, _waited), do: :ok

  # A dead holder's lock out of the way. Two waiters that both found it dead each removed "the"
  # lock, and the second's would be the first's new one: moved aside by a rename only one of them
  # wins, and given back when what it moved is a live holder's after all.
  defp unstale(lock) do
    aside = "#{lock}.#{System.pid()}-#{System.unique_integer([:positive])}"

    with :ok <- File.rename(lock, aside),
         true <- held?(lock, aside),
         do: File.ln(aside, lock)

    File.rm(aside)
    true
  end

  # by another VM that is alive, or by a check of this one that still runs (`file`: the lock's
  # contents, moved aside)
  defp held?(lock, file \\ nil) do
    case File.read(file || lock) do
      # made and not yet written: its holder is between the two
      {:ok, ""} ->
        case File.stat(file || lock, time: :posix) do
          {:ok, %{mtime: at}} -> System.os_time(:second) - at < 5
          _ -> false
        end

      {:ok, held} ->
        alive?(lock, String.split(held), System.pid())

      _ ->
        false
    end
  end

  defp alive?(lock, [own, token], own), do: :global.whereis_name({Run, :check, lock, token}) != :undefined
  defp alive?(_lock, [own | _], own), do: false

  defp alive?(_lock, [pid | _], _own),
    do: match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
end
