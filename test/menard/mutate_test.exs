defmodule Menard.MutateTest do
  use ExUnit.Case, async: true

  alias Menard.Verbs.Mutate

  setup do
    dir = Path.join(System.tmp_dir!(), "mutate-#{System.pid()}-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, "mix.exs"), "")
    File.write!(Path.join(dir, "a.ex"), "one\nguard\nthree\n")
    File.write!(Path.join(dir, "test/a_test.exs"), "")
    %{dir: dir}
  end

  # a runner that reads the file as the run sees it: red when the guard line is gone
  defp seeing(dir, seen) do
    fn _dir, "test", _args ->
      text = File.read!(Path.join(dir, "a.ex"))
      send(seen, {:saw, text})

      if text =~ "guard",
        do: %{ok: true, failures: []},
        else: %{ok: false, failures: [%{kind: "test", message: "x"}]}
    end
  end

  test "a blanked line the test notices is red, and the file is back as it was", %{dir: dir} do
    assert {:ok, %{mutations: [m]}} =
             Mutate.run(%{at: ["a.ex:2"], test: "test/a_test.exs", root: dir, run: seeing(dir, self())})

    assert %{mutated: "a.ex:2", result: "red", failures: [_]} = m
    assert_received {:saw, "one\n\nthree\n"}
    assert File.read!(Path.join(dir, "a.ex")) == "one\nguard\nthree\n"
  end

  test "a line the test does not notice is green; several are each run alone", %{dir: dir} do
    assert {:ok, %{mutations: [one, two]}} =
             Mutate.run(%{
               at: ["a.ex:1", "a.ex:2-3"],
               test: "test/a_test.exs",
               with: "x",
               root: dir,
               run: seeing(dir, self())
             })

    assert one.result == "green"
    assert two.result == "red"
    assert_received {:saw, "x\nguard\nthree\n"}
    assert_received {:saw, "one\nx\n"}
    assert File.read!(Path.join(dir, "a.ex")) == "one\nguard\nthree\n"
  end

  test "the file is restored when the run crashes", %{dir: dir} do
    assert_raise RuntimeError, fn ->
      Mutate.run(%{at: ["a.ex:2"], test: "test/a_test.exs", root: dir, run: fn _, _, _ -> raise "boom" end})
    end

    assert File.read!(Path.join(dir, "a.ex")) == "one\nguard\nthree\n"
  end

  test "a mutation that only breaks the build is broke, not red", %{dir: dir} do
    run = fn _, _, _ -> %{ok: false, failures: [%{kind: "compile", message: "x"}]} end

    assert {:ok, %{mutations: [%{result: "broke"}]}} =
             Mutate.run(%{at: ["a.ex:2"], test: "t.exs", root: dir, run: run})
  end

  test "a run failing only on a timeout or a lock is not red", %{dir: dir} do
    for {kind, result} <- [{"timeout", "timeout"}, {"lock", "broke"}] do
      run = fn _, _, _ -> %{ok: false, failures: [%{kind: kind, message: "x"}]} end

      assert {:ok, %{mutations: [%{result: ^result}]}} =
               Mutate.run(%{at: ["a.ex:2"], test: "t.exs", root: dir, run: run})
    end
  end

  test "a mutation with no time left is not written", %{dir: dir} do
    run = fn _, _, _ -> %{ok: true, failures: []} end

    assert {:ok, %{mutations: [%{result: "timeout"}]}} =
             Mutate.run(%{at: ["a.ex:2"], test: "t.exs", root: dir, run: run, timeout: 30_000})

    assert File.read!(Path.join(dir, "a.ex")) == "one\nguard\nthree\n"
  end

  test "a target past the file's end, or with no line, is refused before anything is written", %{dir: dir} do
    assert {:error, why} = Mutate.run(%{at: ["a.ex:9"], test: "t.exs", root: dir})
    assert why =~ "3 lines"
    assert {:error, _} = Mutate.run(%{at: ["a.ex"], test: "t.exs", root: dir})
    assert File.read!(Path.join(dir, "a.ex")) == "one\nguard\nthree\n"
  end
end
