# required into the VM, not compiled with the project: here, before the module that calls it compiles
# (`run test` has required it already)
if not Code.ensure_loaded?(Menard.ExUnitFormatter),
  do: Code.require_file(Application.app_dir(:menard, "priv/ex_unit_formatter.exs"))

defmodule Menard.ExUnitFormatterTest do
  # The formatter `run test` requires into a host's VM (priv/ex_unit_formatter.exs), by its
  # callbacks: what it leaves in its file is the whole of what the reply says of the tests.
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Menard.ExUnitFormatter

  test "a snapshot due as the suite ends does not write the emptied state over the suite's", %{tmp_dir: dir} do
    out = Path.join(dir, "held")
    {:ok, state} = ExUnitFormatter.init([])
    state = %{state | out: out, tests: 3, failed: 1}

    {:noreply, state} = ExUnitFormatter.handle_cast({:suite_finished, %{}}, state)
    {:noreply, _state} = ExUnitFormatter.handle_info(:snapshot, state)

    assert %{tests: 3, failed: 1} = out |> File.read!() |> :erlang.binary_to_term()
  end

  test "a snapshot is never seen half written: a run killed at its deadline is read mid-snapshot", %{
    tmp_dir: dir
  } do
    out = Path.join(dir, "held")
    {:ok, state} = ExUnitFormatter.init([])
    state = %{state | out: out, tests: 1, failures: [String.duplicate("x", 4_000_000)]}
    File.write!(out, :erlang.term_to_binary(%{tests: 0}))

    writer =
      Task.async(fn -> for _ <- 1..30, do: ExUnitFormatter.handle_info(:snapshot, state) end)

    seen = read_until_done(out, writer, [])

    assert seen != []
    assert Enum.all?(seen, &match?({:ok, %{}}, &1))
  end

  defp read_until_done(out, writer, seen) do
    seen =
      case File.read(out) do
        {:ok, bin} -> [decode(bin) | seen]
        {:error, _} -> seen
      end

    case Task.yield(writer, 0) do
      nil -> read_until_done(out, writer, seen)
      {:ok, _} -> seen
    end
  end

  defp decode(bin) do
    {:ok, :erlang.binary_to_term(bin)}
  rescue
    ArgumentError -> :torn
  end
end
