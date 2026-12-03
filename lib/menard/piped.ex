defmodule Menard.Piped do
  @moduledoc """
  A test run (or a precommit, or a credo) piped through `tail`, `head` or `grep`, run through
  `menard run` in its place.

  Across 288 of the operator's sessions, 90% of test and gate runs were piped to cut their output
  down, and 40% were run again with no edit between, to see a different slice of the same failure:
  the pipe keeps the summary and drops the failure, and the suite is run twice to read it once.
  `menard run` answers one JSON line: `ok`, the counts, and each failure with its file, line and
  message, so nothing is cut and nothing is run again.

  The command is rewritten before it runs, not refused: what was asked for is what is done, the
  tests run, and no call is lost to a refusal. A command that ends in one test run and its pipe
  is rewritten, the commands before it kept (`mix compile && mix test … | tail`: the raw output,
  and the run made again through menard, Symphony 01); one with a command after the run is left
  as it was written, as is a run that is not piped at all.
  """

  # kept around the run: the commands before it (`&&` or `;`, no pipe in them), `time`, and
  # `mise exec … --` (the project's toolchain); a subshell's parens are dropped, and only a pair
  # is taken
  @pipe ~S"\s*\|\s*(?:tail|head|grep)\b[^|;&()]*"
  @piped Regex.compile!(
           ~S/^\s*(?<cd>(?:(?:"[^"]*"|'[^']*'|[^|;&()<>"'\n])+(?:&&|;)\s*)*)(?<time>time\s+)?(?<open>\(\s*)?/ <>
             ~S/(?<env>(?:\w+=\S*\s+)*)(?<mise>mise\s+(?:exec|x)\s+(?:[^\s;&|()]+\s+)*?--\s+)?(?<set>(?:\w+=\S*\s+)*)/ <>
             ~S/mix\s+(?<task>test|precommit|credo)(?![\w.])(?<args>[^|;&<>()]*?)(?:\s*2>&1)?(?:/ <>
             @pipe <> ~S")+(?(<open>)\s*\))\s*$"
         )

  @doc "The command `menard run` stands in for `command` with, or nil where it stands as written."
  @spec rewritten(String.t(), String.t()) :: String.t() | nil
  def rewritten(command, menard) do
    case Regex.named_captures(@piped, command) do
      %{
        "cd" => cd,
        "time" => time,
        "env" => env,
        "mise" => mise,
        "set" => set,
        "task" => task,
        "args" => args
      } ->
        cd <> time <> kept(env) <> mise <> kept(set) <> menard <> " run " <> verb(task, String.trim(args))

      nil ->
        nil
    end
  end

  @doc "What is so in this session, said at its start."
  @spec upfront(String.t()) :: String.t()
  def upfront(menard) do
    "Tests run with `#{menard} run test [FILE[:LINE] …]`, and a change is finished on " <>
      "`#{menard} run check` (format, warnings as errors, the whole suite): the answer is one JSON " <>
      "line, `ok`, the counts, and every failure with its file, line and message, a failed assertion " <>
      "with its left and right. Read it whole. Past the third failure a message is cut to its first " <>
      "line, and its code, left and right to 200 characters; in the first three, a message, left or " <>
      "right over 2,000 characters is cut. A cut code, left, right or long message says how many " <>
      "characters it left out, and the rest is in the `log` the reply names: read that, never run " <>
      "again to see more. " <>
      "The check is its own call: read its answer before a push, as a push joined to it in one " <>
      "command runs whether it passed or not. " <>
      "`mix test`'s own flags pass through, and what they would print is in the reply: `--slowest 10` " <>
      "and `--slowest-modules 10` answer as `slowest` and `slowest_modules`. A " <>
      "`mix test` or `mix precommit` piped through tail, head or grep is run as these in its place. " <>
      "`#{menard} …` itself runs bare: its reply piped into a filter that ends the line is run " <>
      "without it (commands after a `;` or a line break run as written), and refused where `&&` follows. " <>
      "A build or a test run is `#{menard} run build|test` (`compile` only checks), not `mise run build|test` or a bare " <>
      "`zig build`."
  end

  # menard's run picks the env itself; any other variable changes what the tests do
  defp kept(assignments), do: String.replace(assignments, ~r/\bMIX_ENV=\S*\s+/, "")

  defp verb("precommit", _args), do: "check"
  defp verb("credo", ""), do: "credo"
  defp verb("credo", args), do: "credo " <> args
  defp verb("test", ""), do: "test"
  defp verb("test", args), do: "test " <> args
end
