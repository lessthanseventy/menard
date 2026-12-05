defmodule Menard.Test.Tiers do
  @moduledoc """
  The suite's tiers: groups of tests against real processes (the launcher and an install, zig
  builds, repeated host mix runs) that each guard one part of menard and together cost two fifths
  of the suite's CPU. A module joins one with `@moduletag tier: NAME`. A branch's suite leaves a
  tier out when nothing the branch changed is on the tier's paths; where nothing differs from main
  (main itself, a release, CI) every tier runs, and so does a run that names its test files.
  """

  # what every tier stands on: a change here runs them all
  @always ~w(mix.exs mix.lock mise.toml .tool-versions .formatter.exs config/ test/test_helper.exs test/support/ scripts/gate.sh)

  @tiers %{
    launcher: ~w(bin/ scripts/ hooks/ priv/ .claude-plugin/ lib/mix/ lib/menard.ex lib/menard/application.ex
         lib/menard/cli.ex lib/menard/door.ex lib/menard/mcp.ex lib/menard/mcp/ lib/menard/verbs.ex
         lib/menard/verbs/),
    zig_runner:
      ~w(lib/menard.ex lib/menard/run.ex lib/menard/run/zig.ex lib/menard/run/zig/ lib/menard/run/tasks.ex
         lib/menard/run/output.ex lib/menard/run/progress.ex lib/menard/run/lock.ex lib/menard/run/lint.ex
         lib/menard/verbs/run.ex lib/menard/verbs.ex),
    flaky: ~w(lib/menard.ex lib/menard/run.ex lib/menard/run/flaky.ex lib/menard/run/judge.ex
         lib/menard/run/flakes.ex lib/menard/run/mix_runner.ex lib/menard/run/slot.ex
         lib/menard/run/tasks.ex lib/menard/run/zig.ex lib/menard/run/output.ex
         lib/menard/run/progress.ex lib/menard/verbs/run.ex priv/ex_unit_formatter.exs
         lib/menard/run/last.ex lib/menard/run/again.ex lib/menard/run/again/ lib/menard/run/stages.ex
         lib/menard/run/lock.ex lib/menard/run/lint.ex lib/menard/run/flake_lint.ex
         lib/menard/run/formatter_config.ex)
  }

  @doc "Every tier's paths and the paths all of them stand on, for the test that each still exists."
  @spec paths() :: %{atom() => [String.t()]}
  def paths, do: Map.put(@tiers, :always, @always)

  @doc """
  The tiers a suite leaves out when `changed` is every file its branch changed: those with no
  changed file on their paths and no changed test file of their own (`tagged`, a tier's changed
  test files). None when nothing changed, or when a file all tiers stand on did.
  """
  @spec skipped([String.t()], %{atom() => [String.t()]}) :: [atom()]
  def skipped(changed, tagged \\ %{})
  def skipped([], _tagged), do: []

  def skipped(changed, tagged) do
    if Enum.any?(changed, &on?(&1, @always)) do
      []
    else
      for {tier, paths} <- @tiers,
          not Enum.any?(changed, &on?(&1, paths)),
          not Map.has_key?(tagged, tier),
          do: tier
    end
  end

  @doc """
  The tiers the suite started with `argv` in the checkout `root` leaves out: none when the run
  names test files, when HEAD is `main` (whatever the working tree holds), or when git cannot say
  what differs from `main`.
  """
  @spec skipped_here(Path.t(), [String.t()]) :: [atom()]
  def skipped_here(root, argv) do
    # HEAD at main (main itself, `bin/release`'s gate with CHANGELOG.md not yet committed) runs all
    with false <- Enum.any?(argv, &(&1 =~ ~r{_test\.exs|(^|/)test/})),
         {:ok, [head, main]} when head != main <- git(root, ~w(rev-parse HEAD main)),
         {:ok, branch} <- git(root, ~w(diff --name-only main...HEAD)),
         {:ok, tree} <- git(root, ~w(status --porcelain --untracked-files=all)) do
      changed = Enum.uniq(branch ++ Enum.map(tree, &String.slice(&1, 3..-1//1)))
      skipped(changed, tagged(root, changed))
    else
      _ -> []
    end
  end

  defp on?(file, paths),
    do: Enum.any?(paths, &(file == &1 or (String.ends_with?(&1, "/") and String.starts_with?(file, &1))))

  defp tagged(root, changed) do
    for file <- changed,
        String.ends_with?(file, "_test.exs"),
        {:ok, source} <- [File.read(Path.join(root, file))],
        [_, tier] <- Regex.scan(~r/@moduletag tier: :(\w+)/, source),
        into: %{},
        do: {String.to_existing_atom(tier), [file]}
  end

  defp git(root, args) do
    case System.cmd("git", args, cd: root, stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.split(out, "\n", trim: true)}
      _ -> :error
    end
  end
end
