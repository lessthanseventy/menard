defmodule Menard.RunFlakyHuntTest do
  # `run test --flaky`: files repeated by seed, order and load. Real mix runs in a tmp project, apart
  # from the other run tests (each is several runs of a host's mix).
  use ExUnit.Case, async: true

  alias Menard.Run
  alias Menard.Run.Flaky
  alias Menard.Test.Host

  @moduletag timeout: 300_000
  @moduletag :tmp_dir

  defp project(dir) do
    Host.mix_project(dir, :hunt)
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")
  end

  test "a test that fails one run in three is named with its rate and a seed that reproduces it", %{
    tmp_dir: dir
  } do
    project(dir)

    File.write!(Path.join(dir, "test/third_test.exs"), """
    defmodule ThirdTest do
      use ExUnit.Case

      test "steady", do: assert(true)

      test "one in three" do
        assert rem(ExUnit.configuration()[:seed], 3) != 0
      end
    end
    """)

    # six runs, seeds 1, 7920, 15839, 23758, 31677, 39596: the 2nd and 5th are multiples of three
    reply = Run.lean(Run.result(dir, "test", ["--flaky", "--runs", "6", "test/third_test.exs"]))

    assert %{ok: false, runs: 6, results: results, failures: [failure]} = reply
    assert %{name: "one in three", kind: "flaky", message: message} = failure
    assert message =~ "passed 4 of 6 runs"

    assert [
             %{name: "steady", runs: 6, passes: 6},
             %{
               name: "one in three",
               runs: 6,
               passes: 4,
               miss: %{seed: seed, order: "with neighbours", load: false}
             }
           ] = results

    assert seed == 7920

    # the seed it names fails the test again, run on its own
    assert %{ok: false} =
             Run.lean(Run.result(dir, "test", ["--seed", Integer.to_string(seed), "test/third_test.exs"]))
  end

  test "a steady test is every run of every run", %{tmp_dir: dir} do
    project(dir)

    File.write!(
      Path.join(dir, "test/steady_test.exs"),
      "defmodule SteadyTest do\n  use ExUnit.Case\n  test \"a\", do: :ok\nend\n"
    )

    File.write!(
      Path.join(dir, "test/other_test.exs"),
      "defmodule OtherTest do\n  use ExUnit.Case\n  test \"b\", do: :ok\nend\n"
    )

    assert %{ok: true, runs: 5, results: [%{name: "a", runs: 5, passes: 5}]} =
             Run.lean(Run.result(dir, "test", ["--flaky", "--runs", "5", "test/steady_test.exs"]))
  end

  test "a file of a language it cannot repeat is refused by name", %{tmp_dir: dir} do
    project(dir)
    File.write!(Path.join(dir, "src.zig"), "")

    assert %{ok: false, failures: [%{message: message}]} =
             Run.lean(Run.result(dir, "test", ["--flaky", "src.zig"]))

    assert message =~ "src.zig"
    assert message =~ "zig"
  end

  test "a hunt names no files: refused, not green", %{tmp_dir: dir} do
    project(dir)
    assert %{ok: false, failures: [%{message: message}]} = Run.lean(Run.result(dir, "test", ["--flaky"]))
    assert message =~ "--flaky takes the test files"
  end

  test "seeds differ run to run and repeat across hunts" do
    seeds = Enum.map(0..5, &Flaky.seed/1)
    assert length(Enum.uniq(seeds)) == 6
    assert seeds == Enum.map(0..5, &Flaky.seed/1)
  end
end
