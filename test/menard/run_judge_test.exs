defmodule Menard.RunJudgeTest do
  # `run judge`: a red run's failed tests run again alone, each answered broken, flaky or
  # unreproduced. Real mix runs in a tmp project, so apart from the other run tests.
  use ExUnit.Case, async: true

  alias Menard.Run
  alias Menard.Test.Host

  @moduletag timeout: 300_000
  @moduletag :tmp_dir

  defp project(dir, files) do
    Host.mix_project(dir, :judged)
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")
    for {name, body} <- files, do: File.write!(Path.join(dir, "test/#{name}"), body)
  end

  test "a test that always fails is broken", %{tmp_dir: dir} do
    project(dir, %{
      "a_test.exs" => "defmodule ATest do\n use ExUnit.Case\n test \"nope\" do\n assert 1 == 2\n end\nend\n"
    })

    assert %{ok: false} = Run.result(dir, "test", [])

    assert %{judged: [%{name: "nope", verdict: "broken", runs: 3, passes: 0, message: _}], broken: 1} =
             Run.result(dir, "judge", ["--runs", "3"])
  end

  test "a test that fails on one seed in three is flaky, with its pass rate and a failing seed", %{
    tmp_dir: dir
  } do
    project(dir, %{
      "a_test.exs" => """
      defmodule ATest do
        use ExUnit.Case
        test "by seed" do
          assert rem(ExUnit.configuration()[:seed], 3) != 0
        end
      end
      """
    })

    assert %{ok: false} = Run.result(dir, "test", ["--seed", "3"])

    # seeds 3 (the red run's), 1, 2, 4, 5, 6: 3 and 6 fail, each counted once
    assert %{judged: [%{verdict: "flaky", runs: 6, passes: 4, seed: 3, message: _}], flaky: 1} =
             Run.result(dir, "judge", ["--runs", "6"])
  end

  test "a test that fails only after a named neighbour is flaky with the order", %{tmp_dir: dir} do
    project(dir, %{
      "a_test.exs" => """
      defmodule ATest do
        # async modules all run before the sync ones: the poison is always first
        use ExUnit.Case, async: true
        test "poisons" do
          Application.put_env(:judged, :dirty, true)
        end
      end
      """,
      "b_test.exs" => """
      defmodule BTest do
        use ExUnit.Case
        test "victim" do
          refute Application.get_env(:judged, :dirty)
        end
      end
      """
    })

    assert %{flaky: [%{name: "victim"}]} = Run.result(dir, "test", ["--seed", "0"])

    assert %{
             judged: [
               %{name: "victim", verdict: "flaky", passes: 2, order: ["test/a_test.exs", "test/b_test.exs"]}
             ]
           } =
             Run.result(dir, "judge", ["--runs", "2"])
  end

  test "a failure that passes every way is unreproduced, not green", %{tmp_dir: dir} do
    project(dir, %{
      "a_test.exs" => """
      defmodule ATest do
        use ExUnit.Case
        test "once" do
          flag = Path.join(File.cwd!(), "ran")
          if File.exists?(flag), do: :ok, else: (File.write!(flag, "x"); flunk("first time"))
        end
      end
      """
    })

    assert %{flaky: [%{name: "once"}]} = Run.result(dir, "test", [])

    assert %{ok: false, judged: [%{verdict: "unreproduced", passes: 2}], unreproduced: 1} =
             Run.result(dir, "judge", ["--runs", "2"])
  end

  test "a later run that is not red test failures is not judged as the last run", %{tmp_dir: dir} do
    project(dir, %{
      "a_test.exs" => "defmodule ATest do\n use ExUnit.Case\n test \"nope\" do\n assert 1 == 2\n end\nend\n"
    })

    assert %{ok: false} = Run.result(dir, "test", [])

    File.write!(
      Path.join(dir, "test/a_test.exs"),
      "defmodule ATest do\n use ExUnit.Case\n test \"nope\" do\n assert true\n end\nend\n"
    )

    assert %{ok: true} = Run.result(dir, "test", [])

    assert %{
             ok: false,
             failures: [
               %{kind: "judge", message: "the last run in this checkout was not a red test run" <> _}
             ]
           } =
             Run.result(dir, "judge", [])
  end

  test "a last run that failed but not in a test names what it failed", %{tmp_dir: dir} do
    project(dir, %{
      "a_test.exs" => "defmodule ATest do\n use ExUnit.Case\n test \"nope\" do\n assert 1 == 2\n end\nend\n"
    })

    assert %{ok: false} = Run.result(dir, "test", [])

    File.write!(
      Path.join(dir, "test/a_test.exs"),
      "defmodule ATest do\n use ExUnit.Case\n test \"x\" do\n oops(\n end\nend\n"
    )

    assert %{ok: false} = Run.result(dir, "test", [])

    assert %{
             ok: false,
             failures: [%{kind: "judge", message: "the last run's failures are not mix tests" <> _}]
           } =
             Run.result(dir, "judge", [])
  end

  test "with no red run it refuses, and says why", %{tmp_dir: dir} do
    project(dir, %{})

    assert %{
             ok: false,
             failures: [
               %{kind: "judge", message: "the last run in this checkout was not a red test run" <> _}
             ]
           } =
             Run.result(dir, "judge", [])
  end
end
