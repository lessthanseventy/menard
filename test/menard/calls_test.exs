defmodule Menard.CallsTest do
  # A take-up purges and reloads modules, and a purge kills a process still running the old code:
  # it waits for the calls in flight, and holds new ones back while it runs.
  use ExUnit.Case, async: false

  alias Anubis.Server.Frame
  alias Menard.Calls
  alias Menard.MCP.Reply

  @slow """
  defmodule Menard.CallsTest.Slow do
    def call(%{test: test}, frame) do
      send(test, {:slow, self()})
      receive do: (:go -> {:reply, :answered, frame})
    end
  end
  """

  defp slow_call do
    test = self()
    [{slow, beam}] = Code.compile_string(@slow)
    call = Task.async(fn -> Reply.bounded(slow, %{test: test}, Frame.new(), 10_000) end)
    assert_receive {:slow, pid}, 5_000

    reload = fn ->
      :code.purge(slow)
      match?({:module, _}, :code.load_binary(slow, ~c"slow.beam", beam))
    end

    {call, pid, reload}
  end

  test "a take-up waits for a call in flight, which still gets its answer" do
    test = self()
    {call, pid, reload} = slow_call()

    # twice: the second purge is of the code the call is still running
    take_up =
      Task.async(fn ->
        Calls.alone(fn ->
          reload.()
          reload.()
          send(test, :took_up)
        end)
      end)

    refute_receive :took_up, 200

    send(pid, :go)
    assert {:reply, :answered, _frame} = Task.await(call)
    assert {:ok, :took_up} = Task.await(take_up)
  end

  test "a call that comes while a take-up waits runs after it" do
    test = self()
    {call, pid, reload} = slow_call()

    take_up = Task.async(fn -> Calls.alone(fn -> reload.() and send(test, :took_up) end) end)
    refute_receive :took_up, 200
    later = Task.async(fn -> Calls.run(fn -> send(test, :later) end) end)
    refute_receive :later, 200

    send(pid, :go)
    assert_receive first when first in [:took_up, :later], 5_000
    assert first == :took_up
    assert_receive :later, 5_000
    Enum.each([call, take_up, later], &Task.await/1)
  end

  test "a take-up that calls in flight outlast gives way, and the calls held behind it go on" do
    {call, pid, reload} = slow_call()

    assert {:error, :busy} = Calls.alone(reload, 100)
    assert Calls.run(fn -> :ran end) == :ran

    send(pid, :go)
    assert {:reply, :answered, _frame} = Task.await(call)
  end
end
