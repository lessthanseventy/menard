defmodule Menard.RunStagesTest do
  use ExUnit.Case, async: true

  alias Menard.Run.Stages

  test "each alias step's wall time is read from mix's trace, nested tasks left out" do
    out = """
    -> Running mix loadconfig
    <- Ran mix loadconfig in 2ms
    -> Running mix format --check-formatted
    <- Ran mix format --check-formatted in 40ms
    -> Running mix compile --warnings-as-errors
    -> Running mix deps.loadpaths (inside App)
    <- Ran mix deps.loadpaths in 2ms (inside App)
    <- Ran mix compile --warnings-as-errors in 12345ms
    -> Running mix test_no_leaks
    Finished in 150.2 seconds (10.1s async, 140.1s sync)
    <- Ran mix test_no_leaks in 160000ms
    """

    assert %{
             stages: [
               %{step: "format --check-formatted", s: 0.04},
               %{step: "compile --warnings-as-errors", s: 12.35},
               %{step: "test_no_leaks", s: 160.0}
             ],
             suite: "Finished in 150.2 seconds (10.1s async, 140.1s sync)"
           } = Stages.read(out)
  end

  test "a trace with no timings reads as nothing" do
    assert %{stages: []} = Stages.read("plain output\n")
  end
end
