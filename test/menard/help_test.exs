defmodule Menard.HelpTest do
  # `--help`: what the verbs are for, by example. What it shows is held to what menard takes: an
  # example that is refused teaches the wrong call.
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Menard.Verbs.Help
  alias Menard.Verbs.Noun
  alias Mix.Tasks.Menard.Clause
  alias Mix.Tasks.Menard.Outline

  @bin Path.expand("../../bin/menard", __DIR__)

  test "every verb a caller runs is in the help, and the plumbing is not" do
    {out, 2} = System.cmd(@bin, ["--frozen", "nosuch"], stderr_to_stdout: true)
    [_, listed] = Regex.run(~r/\(([a-z|]+)\)/, out)
    assert Enum.sort(Help.verbs()) == Enum.sort(String.split(listed, "|") -- ~w(mcp guard hook help))
  end

  test "a verb's own task answers --help, as `mix menard.outline --help` is asked in a host" do
    for flag <- ["--help", "-h"],
        {task, verb} <- [{Outline, "outline"}, {Mix.Tasks.Menard.Rename, "rename"}] do
      out = capture_io(fn -> task.run([flag]) end)
      assert {:ok, %{text: text}} = Help.run(%{verb: verb})
      assert out == String.trim_trailing(text) <> "\n"
    end
  end

  test "--help after a noun's own verb is the noun's help, as `clause move --help` is asked" do
    assert {:ok, %{text: text}} = Help.run(%{verb: "clause"})

    for argv <- [["move", "--help"], ["move", "lib/a.ex", "-h"]] do
      assert capture_io(fn -> Clause.run(argv) end) == String.trim_trailing(text) <> "\n"
    end
  end

  test "the overview names each verb, what it is for, and a call by this menard's path" do
    assert {:ok, %{text: text}} = Help.run(%{})

    for verb <- Help.verbs() do
      assert text =~ ~r/^  #{verb}\s+\S/m, "no line for #{verb}"
      assert text =~ "#{Menard.bin()} #{verb}", "no example of #{verb}"
    end

    refute text =~ ~r/(?<![\w\/])menard (edit|rename|run|clause) /
  end

  test "a verb's help is its examples, the calls it takes and what it says of itself" do
    assert {:ok, %{text: text}} = Help.run(%{verb: "clause"})
    assert text =~ "#{Menard.bin()} clause split lib/shop.ex"
    assert text =~ "#{Menard.bin()} clause insert_at FILE MODULE CODE"
    assert text =~ "the clause's CURRENT head"

    assert {:ok, %{text: text}} = Help.run(%{verb: "edit"})
    assert text =~ "<<<<<<< SEARCH"
    assert text =~ "found exactly once"

    assert {:error, why} = Help.run(%{verb: "nope"})
    assert why =~ "no verb nope"
  end

  test "find and outline take their calls and flags from the noun, as every generated task does" do
    for verbs <- [Menard.Verbs.Find, Menard.Verbs.Outline], noun = Noun.of(verbs) do
      assert is_map_key(noun, :cli), "#{noun.name} declares no cli"
      refute is_map_key(noun, :usage), "#{noun.name} names its flags a second time, in usage"
      assert Noun.usage(noun) =~ "--json"
      assert {:ok, %{text: text}} = Help.run(%{verb: noun.name})
      assert text =~ Menard.CLI.as_run(Noun.usage(noun))
    end

    for {task, argv} <- [{Mix.Tasks.Menard.Find, ["calls", "go", "--help"]}, {Outline, ["lib/a.ex", "-h"]}] do
      assert capture_io(fn -> task.run(argv) end) =~ "calls:\n"
    end
  end

  test "a verb with a hand-written task lists its calls and flags too" do
    for {verb, flag} <- [
          {"run", "--committed"},
          {"edit", "--retry"},
          {"deps", "--in"}
        ] do
      assert {:ok, %{text: text}} = Help.run(%{verb: verb})
      assert text =~ "calls:", "#{verb} --help lists no calls"
      assert text =~ flag, "#{verb} --help does not name #{flag}"
    end
  end

  test "a verb named in an example's call is one its noun takes" do
    for verbs <- Noun.modules(), noun = Noun.of(verbs), noun[:cli], noun.name in Help.verbs() do
      {:ok, %{text: text}} = Help.run(%{verb: noun.name})
      takes = for {verb, _args} <- noun.cli.shapes, verb, do: String.replace(verb, "_", "-")

      for [_, verb] <- Regex.scan(~r/bin\/menard #{noun.name} ([a-z-]+) \S/, text), takes != [] do
        assert verb in takes, "#{noun.name}'s help shows `#{verb}`, and it takes #{inspect(takes)}"
      end
    end
  end

  test "--help is the help, before a verb and after one" do
    assert {out, 0} = System.cmd(@bin, ["--frozen", "--help"], stderr_to_stdout: true)
    assert out =~ "rename  "
    assert {^out, 0} = System.cmd(@bin, ["--frozen", "help"], stderr_to_stdout: true)
    assert {out, 0} = System.cmd(@bin, ["--frozen", "rename", "--help"], stderr_to_stdout: true)
    assert out =~ "rename: a name changed everywhere it is used"
  end
end
