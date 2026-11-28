defmodule Menard.RunOutputUmbrellaTest do
  use ExUnit.Case, async: true

  alias Menard.Run.Output

  test "an umbrella's apps each print a result, and the check counts them all" do
    out = """
    Finished in 0.1 seconds
    Result: 4 passed

    Finished in 0.1 seconds
    Result: 1/3 passed
    """

    assert %{tests: 7, failed: 2} = Output.parse_check(out, 2, [], System.tmp_dir!())
  end

  test "an umbrella's apps on the older summary are added up too" do
    out = "Finished in 0.1 seconds\n4 tests, 0 failures\n\nFinished in 0.1 seconds\n3 tests, 1 failure\n"
    assert %{tests: 7, failed: 1} = Output.parse_check(out, 2, [], System.tmp_dir!())
  end
end
