defmodule Menard.Calls do
  @moduledoc """
  The calls in flight in this VM, and a take-up of new code that waits for them: a read/write lock.
  Every tool call and door verb is a reader (`run/1`), a purge and reload of modules the writer
  (`alone/2`). A purge kills any process still running the old code, so the writer waits until no
  call is in flight, and holds new ones back while it waits and runs.

  The writer waits a bounded time: a `run check` in flight would otherwise hold every hook behind
  it. Past that, the take-up gives way, and a later call tries it again.
  """
  use GenServer

  @wait 5_000

  @doc "`fun`'s result, run as a call in flight: never while a take-up runs."
  @spec run((-> result)) :: result when result: term()
  def run(fun) do
    {:ok, lock} = GenServer.call(server(), :read, :infinity)

    try do
      fun.()
    after
      GenServer.cast(server(), {:done, lock})
    end
  end

  @doc """
  `fun`'s result, run once no call is in flight, with none let in until it is done; `{:error,
  :busy}` when the calls in flight outlast `wait` ms, and `fun` is not run.
  """
  # not `timeout()`: `:infinity` would reach `Process.send_after/3` in the lock and crash it
  @spec alone((-> result), non_neg_integer()) :: {:ok, result} | {:error, :busy} when result: term()
  def alone(fun, wait \\ @wait) do
    case GenServer.call(server(), {:write, wait}, :infinity) do
      {:ok, lock} ->
        try do
          {:ok, fun.()}
        after
          GenServer.cast(server(), {:done, lock})
        end

      :busy ->
        {:error, :busy}
    end
  end

  @doc "Start the lock, registered as this module."
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok), do: {:ok, %{readers: %{}, writer: nil, queue: :queue.new()}}

  @impl true
  def handle_call(:read, {pid, _} = from, state),
    do: {:noreply, state |> wait(:read, pid, from) |> admit()}

  def handle_call({:write, ms}, {pid, _} = from, state) do
    state = wait(state, :write, pid, from)
    {:value, {:write, lock, _}} = :queue.peek_r(state.queue)
    Process.send_after(self(), {:give_up, lock}, ms)
    {:noreply, admit(state)}
  end

  @impl true
  def handle_cast({:done, lock}, state) do
    Process.demonitor(lock, [:flush])
    {:noreply, state |> drop(lock) |> admit()}
  end

  @impl true
  def handle_info({:DOWN, lock, :process, _pid, _reason}, state),
    do: {:noreply, state |> drop(lock) |> admit()}

  def handle_info({:give_up, lock}, state) do
    case Enum.find(:queue.to_list(state.queue), &match?({_, ^lock, _}, &1)) do
      {:write, ^lock, from} ->
        GenServer.reply(from, :busy)
        Process.demonitor(lock, [:flush])
        {:noreply, state |> drop(lock) |> admit()}

      nil ->
        {:noreply, state}
    end
  end

  # A VM that started on an install without this lock takes it up at a call: it is started then.
  defp server do
    with nil <- Process.whereis(__MODULE__) do
      case Supervisor.start_child(Menard.Supervisor, __MODULE__) do
        {:ok, pid} -> pid
        {:error, {:already_started, pid}} -> pid
      end
    end
  end

  defp wait(state, kind, pid, from) do
    lock = Process.monitor(pid)
    %{state | queue: :queue.in({kind, lock, from}, state.queue)}
  end

  defp drop(state, lock) do
    %{
      state
      | readers: Map.delete(state.readers, lock),
        writer: if(state.writer == lock, do: nil, else: state.writer),
        queue: :queue.filter(&(elem(&1, 1) != lock), state.queue)
    }
  end

  # in the order they came: readers together, up to the first writer, which waits for them
  defp admit(%{writer: nil} = state), do: admit(state, :queue.peek(state.queue))
  defp admit(state), do: state

  defp admit(state, {:value, {:read, lock, from}}) do
    GenServer.reply(from, {:ok, lock})
    admit(%{state | readers: Map.put(state.readers, lock, true), queue: :queue.drop(state.queue)})
  end

  defp admit(%{readers: readers} = state, {:value, {:write, lock, from}}) when map_size(readers) == 0 do
    GenServer.reply(from, {:ok, lock})
    %{state | writer: lock, queue: :queue.drop(state.queue)}
  end

  defp admit(state, _waiting), do: state
end
