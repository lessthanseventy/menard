defmodule Menard.ScriptsTest do
  # What a command may not do where menard is: which commands are refused, and which must not be. A
  # guard that refuses an innocent command gets switched off.
  use ExUnit.Case, async: true

  alias Menard.Scripts

  @menard "/p/bin/menard"
  @edit "python3 - <<'E'\np='lib/shop/cart.ex'\ns=open(p).read()\nopen(p,'w').write(s.replace('a','b'))\nE"

  defp refused?(command), do: Scripts.refused(command, @menard) != nil

  test "a wait on a run's files is refused, and says how to wait" do
    for command <- [
          "until grep -q '\"ok\"' /tmp/menard-run/x.log; do sleep 5; done",
          "while ! test -s /tmp/menard-run/a.result.json; do sleep 2; done; cat /tmp/menard-run/a.result.json",
          "sleep 150; ls /tmp/menard-run",
          "sleep 100 && cat /tmp/menard-run/x.log"
        ] do
      why = Scripts.refused(command, @menard)
      assert why =~ "end your turn", command
      assert why =~ "--wait", command
    end

    # a background task is already running: `--wait` is no advice for it
    why = Scripts.refused("sleep 120; cat /tmp/claude-1000/-home-a-p/abc/tasks/bx12.output", @menard)
    assert why =~ "end your turn"
    refute why =~ "--wait"

    for command <- [
          ~s(git commit -m "hook: refuse a sleep 5 while polling /tmp/menard-run"),
          "ls /tmp/menard-run",
          "cat /tmp/menard-run/x.log",
          "cat /tmp/claude-1000/-home-a-p/abc/tasks/bx12.output",
          "until ! pgrep -f beam >/dev/null; do sleep 2; done",
          "sleep 2"
        ] do
      refute refused?(command), command
    end
  end

  test "a command that runs an interpreter is refused, wherever in it" do
    for command <- [
          @edit,
          "python3 -c 'print(1)'",
          "python script.py",
          "python3.12 x.py",
          "/usr/bin/python3 x.py",
          "cd lib && python3 ../x.py",
          "mix test; perl -pi -e 's/a/b/' notes.md",
          "FOO=1 ruby x.rb",
          "timeout 30 node x.js",
          "nohup python3 x.py &",
          "cat data.json | python3 -m json.tool",
          "echo $(python3 -c 'print(1)')",
          "(node x.js)",
          "if true; then\n  python3 x.py\nfi"
        ] do
      assert refused?(command), "#{inspect(command)} ran"
    end
  end

  test "a project's own tool built on node runs, and the refusal and the upfront line say so" do
    for command <- [
          "npm test",
          "npx playwright test",
          "npx -y playwright test",
          "mise exec -- playwright test",
          "mise x -- npm test",
          "mise exec -- npm run lint -- node",
          "mise run e2e",
          "mix excessibility.run"
        ] do
      refute refused?(command), command
    end

    for command <- [
          "mise exec -- node x.js",
          "mise exec node@22 -- node x.js",
          "mise x -- python3 x.py",
          "mise exec -- perl -e 1",
          "npx node x.js",
          "npx -y ruby x.rb",
          "FOO=1 mise exec -- node x.js"
        ] do
      assert refused?(command), "#{inspect(command)} ran"
    end

    for text <- [Scripts.refused("node x.js", @menard), Scripts.upfront(@menard)] do
      assert text =~ "`npx`"
      assert text =~ "`mise exec -- <tool>`"
    end
  end

  test "a command that only names an interpreter runs" do
    for command <- [
          "grep -rn python lib",
          "echo 'run python3 later'",
          "ls node_modules",
          "mix test test/python_test.exs",
          "cat > notes.md <<'EOF'\npython3 x.py\nEOF",
          "git commit -m 'drop the perl script'",
          "git commit -q -m \"a version runs\n\nNot taken: a module run,\npython3 -m json.tool, stays refused\"",
          "which python3 || true",
          "rg 'node' assets/",
          "mix run -e 'IO.puts(1)'",
          "elixir -e 'IO.puts(:ruby)'"
        ] do
      refute refused?(command), "#{inspect(command)} was refused: #{Scripts.refused(command, @menard)}"
    end
  end

  test "a refusal, and what is said up front, name this menard by its path and show an edit" do
    for text <- [Scripts.refused(@edit, @menard), Scripts.upfront(@menard)] do
      assert text =~ "`mcp__plugin_menard_menard__edit`"
      assert text =~ "/p/bin/menard edit --then compile - <<'EOF'"
      assert text =~ "<<<<<<< SEARCH"
      assert text =~ "is from the shell's directory"
    end

    # each shows the edit where its reader stands: the tool's at a start, the shell's to a refused command
    assert Scripts.upfront(@menard) =~ ~s({"edits": [{"file": "lib/a.ex")
    assert Scripts.refused(@edit, @menard) =~ "  lib/a.ex\n  <<<<<<< SEARCH\n  the text to find\n"

    assert Scripts.refused(@edit, @menard) =~ "python3 does not run here"
    assert Scripts.upfront(@menard) =~ "There is no python"
    assert Scripts.upfront(@menard) =~ "`edit` is for any file"
    assert Scripts.upfront(@menard) =~ "elixir -e"
    # a script is not always an edit: waiting on a process was a python loop, refused as one
    assert Scripts.refused(@edit, @menard) =~ "until ! pgrep"
    assert Scripts.refused(@edit, @menard) =~ "jq"
    assert Scripts.upfront(@menard) =~ "/p/bin/menard clause get FILE NAME"
    # no menard is named but by its path: a bare one is whichever the PATH holds first
    refute Scripts.upfront(@menard) =~ ~r/(?<![\w\/])menard (edit|rename|run|clause|outline|find)/
  end

  @tag :tmp_dir

  @tag :tmp_dir
  test "a program the project tracks runs; inline code and a file it does not track are refused", %{
    tmp_dir: dir
  } do
    # eval/run.py, menard's own runner, was refused as a script: a project's committed program is no
    # script written to get around edit. One the agent writes is untracked until committed, and stays refused.
    {_, 0} = System.cmd("git", ["init", "-q", dir])
    File.mkdir_p!(Path.join(dir, "eval"))
    File.write!(Path.join(dir, "eval/run.py"), "print(1)\n")
    File.write!(Path.join(dir, "fix.py"), "print(2)\n")
    {_, 0} = System.cmd("git", ["-C", dir, "add", "eval/run.py"])

    for ok <- [
          "python3 eval/run.py x --suite eval/helpdesk",
          # quoted: a tmp_dir holds the test's name, `;` and all
          "cd '#{dir}' && python3 eval/run.py x > out 2>&1",
          "FOO=1 nohup python3 eval/run.py &"
        ] do
      assert Scripts.refused(ok, @menard, dir) == nil, ok
    end

    for no <- [
          "python3 fix.py",
          "python3 -c 'print(1)'",
          "python3 - <<'E'\nprint(1)\nE",
          "python3 eval/missing.py"
        ] do
      assert Scripts.refused(no, @menard, dir) =~ "does not run here", no
    end
  end

  @tag :tmp_dir

  test "a subagent sent to find a function's callers is answered with find calls" do
    # an Explore subagent to list the calls of Desk.Tickets.transition/2 apart from the event name
    # and element ids that share its word: what find calls does in one call, strings and comments
    # never matched
    prompt =
      "search the whole codebase (lib/ and test/) for every reference to `Tickets.transition`, `transition(` " <>
        "(the Desk.Tickets.transition/2 function), and any place that calls it. List findings as file:line."

    why = Scripts.delegated(prompt, @menard)
    assert why =~ "#{@menard} find calls Desk.Tickets.transition lib test"

    # a job that is more than a search runs, callers mentioned or not; so does a search of no function
    assert Scripts.delegated(
             "Implement the export feature. " <> String.duplicate("Keep its callers working. ", 100),
             @menard
           ) == nil

    assert Scripts.delegated("Find every reference to the word transition in the docs", @menard) == nil
    assert Scripts.delegated("Review Desk.Tickets.transition/2 for bugs", @menard) == nil

    # a brief with work in it is no search, though it names a function and its callers
    for prompt <- [
          "Read lib/billing.ex, refactor Billing.charge/2 to take a struct, then update all callers of " <>
            "Billing.charge and fix the tests",
          "Research on hexdocs how Ecto.Changeset.cast handles empty strings, and summarize usage examples"
        ] do
      assert Scripts.delegated(prompt, @menard) == nil, prompt
    end

    # a brief that only mentions callers or references is no search for them
    for prompt <- [
          "Check Billing.charge/2 for bugs and make sure its callers still compile",
          "Review Billing.charge/2: the references in the docs may be stale, tell me what looks wrong"
        ] do
      assert Scripts.delegated(prompt, @menard) == nil, prompt
    end

    # a build brief that TELLS the subagent to use find calls is no search
    assert Scripts.delegated(
             "Fix the bug in Server.Staffing.explain/1 and add a test. To find its callers use " <>
               "`menard find calls Server.Staffing.explain lib test`, then update each.",
             @menard
           ) == nil
  end

  @tag :tmp_dir

  # `menard … | head -c N` ending the line: what was asked is run, the filter dropped, no call lost
  # to the refusal
  test "menard's reply piped through a filter that ends the line runs bare, the filter dropped" do
    for {command, bare} <- [
          {"/p/bin/menard run test test/a_test.exs | jq -c '.failures[]'",
           "/p/bin/menard run test test/a_test.exs"},
          {"cd /x && bin/menard --frozen clause replace lib/a.ex go/1 x | jq -r .code",
           "cd /x && bin/menard --frozen clause replace lib/a.ex go/1 x"},
          {"/p/bin/menard run check 2>&1 | head -40", "/p/bin/menard run check 2>&1"},
          {"menard run credo --changed | grep b.ex", "menard run credo --changed"},
          {"test -f x && /p/bin/menard run test x | head", "test -f x && /p/bin/menard run test x"},
          {"ls test/*.exs | xargs -n1 /p/bin/menard run test | grep fail | head -3",
           "ls test/*.exs | xargs -n1 /p/bin/menard run test"},
          {"timeout 580 ~/p/bin/menard run check --in server 2>&1 | tail -c 1500",
           "timeout 580 ~/p/bin/menard run check --in server 2>&1"},
          {"( time bin/menard --frozen run credo --changed lib/a.ex ) 2>&1 | tail -3",
           "( time bin/menard --frozen run credo --changed lib/a.ex ) 2>&1"},
          {"cd /x && MIX_ENV=test nohup bin/menard run check | tail -5",
           "cd /x && MIX_ENV=test nohup bin/menard run check"},
          {"bin/menard run test 'a|b' | grep 'x | y'", "bin/menard run test 'a|b'"}
        ] do
      assert Scripts.unfiltered(command) == bare, command
      refute refused?(bare), bare
    end

    for command <- [
          "/p/bin/menard run check",
          "/p/bin/menard run check | sort",
          "git log | head -5",
          "/p/bin/menard run test && git diff | head",
          "echo menard | grep m"
        ] do
      assert Scripts.unfiltered(command) == nil, command
    end
  end

  test "a filter before a `;` is dropped and what follows runs as written, its own filters dropped too" do
    for {command, bare} <- [
          {"/p/bin/menard run test | tail -c 600; git add -A && git commit -m x",
           "/p/bin/menard run test; git add -A && git commit -m x"},
          {"/p/bin/menard run test | tail -c 600; git rebase main | tail -1; /p/bin/menard run credo --changed | head",
           "/p/bin/menard run test; git rebase main | tail -1; /p/bin/menard run credo --changed"},
          {"/p/bin/menard --help | head; /p/bin/menard run test | head -3",
           "/p/bin/menard --help | head; /p/bin/menard run test"}
        ] do
      assert Scripts.unfiltered(command) == bare, command
      refute refused?(bare), bare
    end

    # a line break chains like a `;`, and a heredoc's body is text: only the first filter goes
    assert Scripts.unfiltered("/p/bin/menard run test | tail -3\ngit commit -m x") ==
             "/p/bin/menard run test\ngit commit -m x"

    assert Scripts.unfiltered("/p/bin/menard run test | tail -3\n/p/bin/menard run credo | head\necho x") ==
             "/p/bin/menard run test\n/p/bin/menard run credo\necho x"

    edit = "<<'EOF'\nlib/a.ex\nbin/menard run test | head\nEOF"

    assert Scripts.unfiltered("/p/bin/menard edit - <<'EOF' | jq -c .did\nlib/a.ex\nEOF") ==
             "/p/bin/menard edit - <<'EOF'\nlib/a.ex\nEOF"

    assert Scripts.unfiltered("/p/bin/menard edit - | jq -c .did\n" <> edit) ==
             "/p/bin/menard edit -\n" <> edit

    assert Scripts.unfiltered("for f in a; do /p/bin/menard run test | head\ndone") == nil
    assert Scripts.unfiltered("/p/bin/menard run test | head;; esac") == nil

    assert Scripts.unfiltered("/p/bin/menard run test | head; echo done") ==
             "/p/bin/menard run test; echo done"

    assert Scripts.unfiltered("/p/bin/menard --help | head; echo done") == nil
    assert Scripts.unfiltered_note("a | head; b", "a; b") =~ "the commands after it kept"
  end

  test "a build or a test run started past menard is refused, naming menard run" do
    for command <- [
          "mise run build 2>&1 | tail -3",
          "mise run test",
          "cd /x && zig build",
          "zig build -Doptimize=ReleaseFast",
          "zig build test | tail",
          "zig build test --summary all 2>&1 | tail",
          "zig build --summary all",
          "zig build\ngit status",
          "zig build\r\ngit status",
          "zig build\r",
          "zig test src/a.zig",
          "FOO=1 mise run build; echo done"
        ] do
      assert (Scripts.refused(command, @menard) || "") =~ "#{@menard} run build", command
    end

    for command <- [
          "zig build -h",
          "zig build --help",
          "zig build -h; echo done",
          "zig build --help&& echo done",
          "zig build run",
          "zig build -Dx run",
          "mise run check",
          "mise run install",
          "zig fmt src",
          "echo mise run build",
          "git commit -m 'zig build'"
        ] do
      refute refused?(command), command
    end
  end

  test "a build run past menard with no filter on it is not told it has one" do
    for command <- [
          "zig build test > /tmp/out 2>&1",
          "zig build test",
          "zig build test || exit 1",
          "zig build test > f; ls | head"
        ] do
      why = Scripts.refused(command, @menard)
      assert why =~ "#{@menard} run test", command
      refute why =~ "filter", command
    end

    assert Scripts.refused("zig build test | tail", @menard) =~ "a filter on it drops the summary"
  end

  test "a refused script is told the shell's edit first: the agent refused is in the shell" do
    why = Scripts.refused("python3 -c 'print(1)'", @menard)

    [shell, tool] =
      for text <- ["#{@menard} edit --then compile - <<'EOF'", Scripts.edit_tool()], do: place(why, text)

    assert shell < tool, why

    # at a session's start no one is anywhere yet: the tool, then the shell
    upfront = Scripts.upfront(@menard)
    assert place(upfront, Scripts.edit_tool()) < place(upfront, "#{@menard} edit --then compile - <<'EOF'")
  end

  defp place(text, part) do
    {at, _} = :binary.match(text, part)
    at
  end

  test "menard's help through a filter runs as written: a help has no reply to drop" do
    for command <- [
          "/p/bin/menard --help | head -40",
          "cd /x && ~/p/bin/menard edit --help 2>&1 | head -30",
          "grep -n floki mix.exs; bin/menard --help 2>&1 | head -40; bin/menard edit -h | head -40",
          "bin/menard help run | grep then"
        ] do
      assert Scripts.unfiltered(command) == nil, command
      refute refused?(command), command
    end

    # a help beside a reply that is cut is still that reply cut
    assert refused?("bin/menard --help | head; bin/menard run test | head; echo done")
    assert Scripts.unfiltered("bin/menard --help | head; bin/menard run test | head") != nil
  end

  test "a read verb's reply runs through a filter as written: it has no stages for a filter to hide" do
    for command <- [
          "/p/bin/menard outline lib/a.ex | grep 'def '",
          "cd /x && bin/menard --frozen outline lib/a.ex 2>&1 | head -40",
          "menard find calls A.go lib | grep b.ex",
          "bin/menard clause get lib/a.ex go/1 | jq -r .code",
          "bin/menard module list lib/a.ex | wc -l",
          "bin/menard attr refs lib/a.ex rate | head",
          "bin/menard git diff main HEAD | head",
          "ls lib/*.ex | xargs -n1 /p/bin/menard outline | grep defp | head -3",
          "if true; then bin/menard outline lib/a.ex | head; fi"
        ] do
      assert Scripts.unfiltered(command) == nil, command
      refute refused?(command), command
    end

    # a write beside it is still a write
    assert refused?("bin/menard outline lib/a.ex | head; bin/menard run test | head")
  end

  test "menard's reply piped through a filter is refused where dropping it changes what runs" do
    # a filter over the reply drops what the caller did not think to ask for (the formatter's changes
    # in an edit's `stages`, a failure past the first): what it holds is the answer, whole
    for command <- [
          "for f in lib/a.ex lib/b.ex; do bin/menard module layout $f | jq -c .did; done",
          "/p/bin/menard run test | head && echo done",
          "/p/bin/menard block add t.exs test --label x 'assert 1' >/dev/null",
          "/p/bin/menard run test > /dev/null 2>&1",
          "if true; then bin/menard run test | head; fi",
          # wrapped, as the script ban reads them
          "timeout 180 bin/menard run test test/menard/bin_test.exs:301 2>&1 | tail -60 && echo ok",
          "cd /x && MIX_ENV=test nohup bin/menard run check | tail -5 | sort"
        ] do
      assert Scripts.unfiltered(command) == nil, command
      assert (Scripts.refused(command, @menard) || "") =~ "whole", command
    end

    # the filters an agent reaches for beside grep and head
    for command <- [
          "bin/menard run test | rg fail && echo x",
          "bin/menard run test | wc -l && echo x",
          "bin/menard run test | cat | head && echo x"
        ] do
      assert Scripts.unfiltered(command) == nil, command
      assert (Scripts.refused(command, @menard) || "") =~ "whole", command
    end

    # cat passes the reply whole: nothing dropped, nothing refused
    refute refused?("bin/menard run test | cat && echo x")
    refute refused?("bin/menard run test | cat")
    assert Scripts.unfiltered("bin/menard run test | cat | head -3") == "bin/menard run test"
    assert Scripts.unfiltered("bin/menard run test | wc -l") == "bin/menard run test"

    refute refused?("for f in a b; do echo $f | grep a; done")
    refute refused?("/p/bin/menard run check > gate.json")
    # only stderr thrown away, the reply kept
    refute refused?("/p/bin/menard clause get lib/a.ex go/0 2>/dev/null || sed -n 1,40p lib/a.ex")
    # both thrown away is the reply thrown away, and the refusal says that is what it saw
    assert Scripts.refused("/p/bin/menard run test &>/dev/null", @menard) =~ "/dev/null"
    assert Scripts.refused("/p/bin/menard run test > /dev/null 2>&1", @menard) =~ "/dev/null"
    refute Scripts.refused("/p/bin/menard run test | head", @menard) =~ "/dev/null"
    refute refused?(~s[mix run -e 'IO.inspect(Scripts.refused("bin/menard outline x | head", "m"))'])

    for command <- [
          "/p/bin/menard outline lib/a.ex",
          "/p/bin/menard run test && git diff | head",
          "git log | head -5; /p/bin/menard outline lib/a.ex",
          "echo menard | grep m"
        ] do
      refute refused?(command), command
    end
  end

  test "an interpreter's version, help or module run is no script, and runs" do
    # a version or help is no script (a module run is: `python3 -m json.tool` is jq's here)
    for command <- ["node --version", "python3 -V", "ruby -v", "python3 --help"] do
      refute refused?(command), command
    end

    assert refused?("python3 -c 'print(1)'")
    assert refused?("node -e 'console.log(1)'")
  end

  @tag :tmp_dir

  @tag :tmp_dir

  @tag :tmp_dir
end
