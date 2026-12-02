defmodule Menard.HookPulseTest do
  use ExUnit.Case, async: true

  alias Menard.Verbs.Hook

  @root Path.expand("../..", __DIR__)

  defp hook(dir, fields) do
    session = "p#{System.unique_integer([:positive])}"
    params = Map.merge(%{session: session, call: "c", cwd: dir}, fields)
    {:ok, _} = Hook.run(Map.put(params, :pulse_dir, dir))
    session
  end

  defp lines(dir, session) do
    case File.read(Path.join(dir, session <> ".menard")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      {:error, :enoent} -> []
    end
  end

  @tag :tmp_dir
  test "an edit is a line naming the files it wrote", %{tmp_dir: dir} do
    file = Path.join(dir, "notes.md")
    File.write!(file, "x\n")
    input = JSON.encode!(%{file_path: file})

    session =
      hook(dir, %{event: "PostToolUse", tool: "Edit", input: input, response: JSON.encode!(%{filePath: file})})

    assert [%{"v" => 1, "kind" => "edit", "files" => [^file], "say" => "edited notes.md", "at" => at}] =
             lines(dir, session)

    assert is_integer(at)
  end

  @tag :tmp_dir
  test "a red test run by shell, which fails the command, is a line with its count and first failure",
       %{tmp_dir: dir} do
    red =
      ~s({"ok":false,"tests":210,"failed":3,"failures":[{"at":"test/menard/hooks_test.exs:40","message":"no"}]})

    session =
      hook(dir, %{
        event: "PostToolUseFailure",
        tool: "Bash",
        input: JSON.encode!(%{command: "menard run test test/menard/hooks_test.exs"}),
        error: "Exit code 1\n" <> red
      })

    assert [
             %{
               "kind" => "test",
               "ok" => false,
               "tests" => 210,
               "failed" => 3,
               "at" => "test/menard/hooks_test.exs:40",
               "say" => "tests red, 3 of 210: hooks_test.exs:40"
             }
           ] = lines(dir, session)
  end

  @tag :tmp_dir
  test "a green run through the MCP tool is a line too", %{tmp_dir: dir} do
    text = ~s({"ok":true,"tests":12,"failed":0})

    session =
      hook(dir, %{
        event: "PostToolUse",
        tool: "mcp__plugin_menard_menard__run",
        input: JSON.encode!(%{verb: "test"}),
        response: JSON.encode!([%{type: "text", text: text}])
      })

    assert [%{"kind" => "test", "ok" => true, "tests" => 12, "say" => "tests green, 12"}] =
             lines(dir, session)
  end

  @tag :tmp_dir
  test "a command the hook refuses is a line with the tool and why", %{tmp_dir: dir} do
    session =
      hook(dir, %{event: "PreToolUse", tool: "Bash", input: JSON.encode!(%{command: "python3 -c 'print(1)'"})})

    assert [%{"kind" => "refused", "tool" => "Bash", "say" => "refused Bash: " <> why}] = lines(dir, session)
    assert String.length("refused Bash: " <> why) <= 72
  end

  @tag :tmp_dir
  test "a shell command that is no test run, and a read, write nothing", %{tmp_dir: dir} do
    ls = hook(dir, %{event: "PostToolUse", tool: "Bash", input: JSON.encode!(%{command: "ls"})})
    read = hook(dir, %{event: "PostToolUse", tool: "Read", input: JSON.encode!(%{file_path: "/x.md"})})
    assert lines(dir, ls) == [] and lines(dir, read) == []
  end

  @tag :tmp_dir
  test "with no sessions directory, nothing is written and the hook answers as before", %{tmp_dir: dir} do
    gone = Path.join(dir, "none")

    params = %{
      session: "q1",
      event: "PreToolUse",
      tool: "Bash",
      input: ~s({"command":"python3"}),
      pulse_dir: gone
    }

    assert {:ok, %{deny: _}} = Hook.run(params)
    refute File.exists?(gone)
  end

  @tag :tmp_dir
  test "a long session's file keeps its last lines", %{tmp_dir: dir} do
    file = Path.join(dir, "notes.md")
    session = "long"
    old = String.duplicate(~s({"v":1,"kind":"edit","say":"#{String.duplicate("x", 600)}"}\n), 120)
    File.write!(Path.join(dir, session <> ".menard"), old)

    params = %{session: session, event: "PostToolUse", tool: "Write", input: JSON.encode!(%{file_path: file})}
    {:ok, _} = Hook.run(Map.put(params, :pulse_dir, dir))

    kept = lines(dir, session)
    assert length(kept) == 100
    assert %{"say" => "edited notes.md"} = List.last(kept)
  end

  test "the hooks hear a menard run by MCP, and a failed shell command's error" do
    hooks = @root |> Path.join("hooks/hooks.json") |> File.read!() |> JSON.decode!()

    assert Enum.any?(
             hooks["hooks"]["PostToolUse"],
             &Regex.match?(~r/^(#{&1["matcher"]})$/, "mcp__plugin_menard_menard__run")
           )

    assert [%{"hooks" => [%{"input" => %{"error" => "${error}"}}]}] = hooks["hooks"]["PostToolUseFailure"]
  end
end
