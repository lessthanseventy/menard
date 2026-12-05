defmodule Menard.TestBabylonTest do
  use ExUnit.Case, async: true

  test "the suite's babylon is the fake, never the machine's" do
    assert System.find_executable("babylon") =~ "menard-test-babylon-"
  end
end
