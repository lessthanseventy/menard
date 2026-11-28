defmodule Menard.RunReplyTest do
  # the reply babylon reads: test/fixtures/run_reply/red.json is the shape both sides hold to
  use ExUnit.Case, async: true

  alias Menard.Run

  test "a red reply carries the version and each failure's file and line beside at" do
    result = %{
      ok: false,
      exit: 2,
      tests: 3,
      failed: 1,
      failures: [
        %{
          kind: "test",
          name: "test adds",
          message: "Assertion with == failed",
          at: "test/a_test.exs:7",
          left: "1",
          right: "2"
        }
      ],
      seed: "0"
    }

    golden = "test/fixtures/run_reply/red.json" |> File.read!() |> JSON.decode!()
    assert result |> Run.lean() |> JSON.encode!() |> JSON.decode!() == golden
  end

  test "a failure with no line keeps only its at" do
    assert %{failures: [failure]} =
             Run.lean(%{ok: false, failures: [%{kind: "format", message: "m", at: "lib/a.ex"}]})

    assert failure == %{kind: "format", message: "m", at: "lib/a.ex"}
  end
end
