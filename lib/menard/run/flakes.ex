defmodule Menard.Run.Flakes do
  @moduledoc """
  Flake reruns: running a red run's failing tests again, and what a failure that passes again becomes.
  """

  alias Menard.Run.MixRunner
  alias Menard.Run.Output

  # A check's failures that pass again are flakes. Its own steps (no precommit alias) all ran, credo
  # after the tests too, so none left is green; an alias stops at the task that failed, and what came
  # after it never ran: red still, and the reply says why
  @doc "A check's `reply` after its failing tests were run again; `failed_step` is the precommit step that failed, if one did."
  @spec check_flakes(map(), map(), {String.t(), String.t()} | nil) :: map()
  def check_flakes(run, reply, failed_step) do
    if rerun?(reply, [], run.dir) do
      again =
        reply
        |> flakes(MixRunner.tested(run, ["--failed"], run.log <> ".rerun.exunit"))
        |> record_flakes(run.dir)

      cond do
        not Map.has_key?(again, :flaky) or again.flaky == nil -> reply
        reply[:ran] != nil or not again.ok -> again
        true -> after_flakes(run, again, failed_step)
      end
    else
      reply
    end
  end

  # red with test failures alone, few enough to run again, and not a run that is itself a rerun
  # and one at least in a test file unchanged since HEAD: a red of the agent's own new test is the
  # red it wrote, no flake to look for
  @doc "Whether a red reply has test failures few and old enough to be run again."
  @spec rerun?(map(), [String.t()], String.t()) :: boolean()
  def rerun?(%{ok: false, failures: [_ | _] = failures}, args, dir) do
    changed = Output.changed_tests(dir)

    length(failures) <= 10 and Enum.all?(failures, &(&1[:kind] == "test" and &1[:at] != nil)) and
      Enum.any?(failures, &(not Output.changed?(&1.at, changed))) and
      not Enum.any?(args, &(&1 in ["--failed", "--repeat-until-failure"]))
  end

  def rerun?(_first, _args, _dir), do: false

  # a failure that passed again is a flake; one that failed again stands. A rerun that ran nothing
  # (it did not compile, mix refused) says nothing, and the first run is the answer
  @doc "The `first` reply with the failures that passed in `again` moved to `flaky`."
  @spec flakes(map(), map()) :: map()
  def flakes(first, %{tests: tests} = again) when is_integer(tests) and tests > 0 do
    again_at = MapSet.new(again.failures, & &1[:at])
    {stood, flaked} = Enum.split_with(first.failures, &(&1.at in again_at))

    %{
      first
      | ok: stood == [],
        failed: length(stood),
        failures: stood,
        exit: if(stood == [], do: 0, else: first.exit)
    }
    |> Map.put(
      :flaky,
      if(flaked != [], do: Enum.map(flaked, &Map.take(&1, [:name, :at, :message, :left, :right])))
    )
  end

  def flakes(first, _again), do: first

  # A test that passed on its rerun is evidence the reply alone loses: one JSON line per flake in
  # `flakes.jsonl` under the log directory, for whoever files the ticket
  @doc "Appends each flake of `reply` to `flakes.jsonl` in the log directory."
  @spec record_flakes(map(), String.t()) :: map()
  def record_flakes(%{flaky: [_ | _] = flaky} = reply, dir) do
    at = DateTime.to_iso8601(DateTime.utc_now())
    repo = Path.expand(dir)

    lines =
      for flake <- flaky,
          do:
            JSON.encode!(%{at: at, repo: repo, name: flake.name, test: flake.at, message: flake[:message]}) <>
              "\n"

    File.mkdir_p!(Menard.log_dir())
    File.write!(Path.join(Menard.log_dir(), "flakes.jsonl"), lines, [:append])
    reply
  end

  def record_flakes(reply, _dir), do: reply

  # Every failure a flake, under an alias. A failing `mix test` ends as finished and the alias goes
  # on, so the steps after it ran: one that failed is left open in the trace, and is the failure;
  # none open, every step passed. A test task that exits on failure (this repo's test_no_leaks)
  # stops the alias: its steps after it run here, each its own mix.
  defp after_flakes(_run, again, nil),
    do:
      Map.put(
        again,
        :note,
        "every test failure passed when run again (flaky); the precommit steps after the tests ran, and passed"
      )

  defp after_flakes(run, again, {task, _printed} = failed_step) do
    if String.starts_with?(task, "test") do
      steps = alias_steps(run)
      at = Enum.find_index(steps, &(hd(String.split(&1)) == hd(String.split(task))))

      if at == nil or "<fn>" in steps,
        do:
          Map.put(
            %{again | ok: false},
            :note,
            "every test failure passed when run again (flaky), and the precommit steps after the tests did not run: run check again"
          ),
        else: run_rest(run, again, Enum.drop(steps, at + 1))
    else
      MixRunner.step_named(
        Map.put(
          %{again | ok: false, failures: []},
          :note,
          "every test failure passed when run again (flaky); mix #{task} failed"
        ),
        failed_step
      )
    end
  end

  defp run_rest(run, again, rest) do
    green =
      Map.put(
        %{again | ok: true},
        :note,
        "every test failure passed when run again (flaky); the precommit steps after the tests ran green: #{Enum.join(rest, ", ")}"
      )

    Enum.reduce_while(rest, green, fn step, acc ->
      case MixRunner.mix(run, OptionParser.split(step), slot: true) do
        {_out, 0} ->
          {:cont, acc}

        {out, _status} ->
          red =
            Map.put(
              %{again | ok: false, failures: []},
              :note,
              "every test failure passed when run again (flaky); then mix #{step} failed"
            )

          {:halt, MixRunner.step_named(red, {step, out})}
      end
    end)
  end

  # the precommit alias's steps, as strings; a step that is a function is `<fn>`
  defp alias_steps(run) do
    code =
      ~s|for s <- List.wrap(Mix.Project.config()[:aliases][:precommit]), do: IO.puts(if(is_binary(s), do: s, else: "<fn>"))|

    case MixRunner.mix(run, ["run", "--no-start", "--no-compile", "--no-deps-check", "-e", code], []) do
      {out, 0} ->
        out |> String.split("\n", trim: true) |> Enum.reject(&(&1 =~ ~r/^(Compiling|Generated|==>|warning:)/))

      _ ->
        []
    end
  end
end
