defmodule Menard.Run.Again do
  @moduledoc """
  `run again`: what the checkout's last runs left failing, rerun and nothing else. Every `test`,
  `check` and `e2e` run that got as far as its tests remembers its failures per kind (`test`: ExUnit
  tests by `file:line`, `zig`: Zig tests by name, `e2e`: sections by name) and forgets what it ran
  and saw pass; `plan/2` turns the memory into the runs that repeat exactly those.
  """

  alias Menard.Run.Again.Memory

  @narrowing ~w(--only --stale --test-filter --exclude --include)
  # a failure of one of these kinds means the run stopped before its tests said anything
  @unfinished ~w(compile format timeout lock build error step)

  @doc """
  Remembers what `reply`, the answer of `verb` with `args` in `dir`, failed, for the kinds that
  run covered: a whole run replaces its kinds, a run that names files replaces those files'
  entries, one that names `file:line`, a test filter or an e2e `--only` replaces just those, and
  any other narrowed run only adds. A run that was queued or stopped before its tests changes nothing.
  """
  @spec remember(String.t(), String.t(), [String.t()], map()) :: :ok
  def remember(dir, verb, args, reply) when verb in ~w(test check e2e) do
    failures = reply[:failures] || []

    if (reply[:queued] || Enum.any?(failures, &(&1[:kind] in @unfinished))) or not reached_tests?(verb, reply) do
      :ok
    else
      new =
        Enum.reduce(scopes(verb, args), Memory.read(dir), fn {kind, scope}, memory ->
          kept = kept(Map.get(memory, kind, []), scope)
          Map.put(memory, kind, Enum.uniq(kept ++ entries(failures, kind)))
        end)

      Memory.write(dir, new)
    end
  end

  def remember(_dir, _verb, _args, _reply), do: :ok

  @doc """
  The runs `again` makes, as `{verb, args}`: the remembered failures alone, or with `wider?` one
  ring out (their whole files, and the repo's `smoke` task where it has one). `[]` when nothing
  failed last time.
  """
  @spec plan(String.t(), boolean()) :: [{String.t(), [String.t()]}]
  def plan(dir, wider?) do
    memory = Memory.read(dir)

    calls =
      tests(memory["test"] || [], wider?) ++ zigs(memory["zig"] || [], wider?) ++ e2es(memory["e2e"] || [])

    if calls != [] and wider? and smoke?(dir), do: calls ++ [{"smoke", []}], else: calls
  end

  @doc "The reply of an `again` that had nothing to run."
  @spec nothing() :: map()
  def nothing,
    do: %{
      ok: true,
      v: 1,
      failures: [],
      ran: [],
      said: "nothing failed in this checkout's last run: nothing run"
    }

  @doc "One reply for the runs `again` made: ok if every one was, their failures and counts together."
  @spec merge([{String.t(), [String.t()]}], [map()]) :: map()
  def merge(calls, replies) do
    %{
      ok: Enum.all?(replies, &(&1[:ok] == true)),
      v: 1,
      ran: Enum.map(calls, fn {verb, args} -> Enum.join([verb | args], " ") end),
      failures: Enum.flat_map(replies, &(&1[:failures] || [])),
      tests: replies |> Enum.map(&(&1[:tests] || 0)) |> Enum.sum(),
      failed: replies |> Enum.map(&(&1[:failed] || 0)) |> Enum.sum()
    }
    |> Map.merge(
      replies
      |> Enum.find(%{}, & &1[:queued])
      |> Map.take([:queued, :run, :log, :result, :notify])
    )
  end

  # a test or check that stopped before running anything (format, warnings as errors) says no test count
  defp reached_tests?("e2e", _reply), do: true
  defp reached_tests?(_verb, reply), do: is_integer(reply[:tests]) and reply[:tests] > 0

  defp tests([], _wider?), do: []
  defp tests(entries, false), do: [{"test", Enum.map(entries, & &1["at"])}]
  defp tests(entries, true), do: [{"test", entries |> Enum.map(&file(&1["at"])) |> Enum.uniq()}]

  defp zigs(entries, false), do: Enum.map(entries, &{"test", ["--test-filter", &1["name"]]})

  defp zigs(entries, true) do
    {located, bare} = Enum.split_with(entries, & &1["at"])
    files = located |> Enum.map(&file(&1["at"])) |> Enum.uniq()
    if(files == [], do: [], else: [{"test", files}]) ++ zigs(bare, false)
  end

  defp e2es([]), do: []

  defp e2es(entries) do
    regex = "^(" <> Enum.map_join(entries, "|", &Regex.escape(&1["name"])) <> ")$"
    [{"e2e", ["--only", regex]}]
  end

  defp smoke?(dir) do
    with mise when is_binary(mise) <- System.find_executable("mise") do
      match?({_, 0}, System.cmd(mise, ["tasks", "info", "smoke", "--json"], cd: dir, stderr_to_stdout: true))
    end
  end

  # what a run of `verb` with `args` covers of each kind: :all, :none (only adds), `{:files, fs}`
  # or `{:entries, entries}`
  defp scopes("e2e", ["--only", "^(" <> rest]) do
    names =
      ~r/(?:\\.|[^|\\])+/
      |> Regex.scan(String.trim_trailing(rest, ")$"))
      |> Enum.map(fn [alternative] -> %{"name" => unescape(alternative)} end)

    [{"e2e", {:entries, names}}]
  end

  defp scopes("e2e", args), do: [{"e2e", if("--only" in args, do: :none, else: :all)}]
  defp scopes("check", _args), do: [{"test", :all}, {"zig", :all}]

  defp scopes("test", args) do
    named = Enum.filter(args, &(&1 =~ ~r/\.(exs?|zig)(:\d+)*$/))
    {zig, ex} = Enum.split_with(named, &String.contains?(&1, ".zig"))
    {lined, bare} = Enum.split_with(ex, &(&1 =~ ~r/:\d+$/))

    named_scopes(
      "test",
      Enum.map(lined, &{:entries, %{"at" => &1}}) ++ Enum.map(bare, &{:files, &1})
    ) ++
      named_scopes("zig", Enum.map(zig, &{:files, file(&1)}) ++ filters(args)) ++
      unnamed(args, named ++ filters(args))
  end

  defp filters(["--test-filter", name | rest]), do: [{:entries, %{"name" => name}} | filters(rest)]
  defp filters([_ | rest]), do: filters(rest)
  defp filters([]), do: []

  defp named_scopes(kind, scopes) do
    entries = for {:entries, entry} <- scopes, do: entry
    files = for {:files, file} <- scopes, do: file

    Enum.reject([{kind, {:entries, entries}}, {kind, {:files, files}}], fn {_k, {_t, list}} -> list == [] end)
  end

  defp unnamed(args, []) do
    cond do
      "--failed" in args -> [{"test", :all}]
      Enum.any?(args, &(&1 in @narrowing)) -> [{"test", :none}, {"zig", :none}]
      true -> [{"test", :all}, {"zig", :all}]
    end
  end

  defp unnamed(_args, _named), do: []

  defp unescape(text), do: String.replace(text, ~r/\\(.)/, "\\1")

  defp kept(_old, :all), do: []
  defp kept(old, :none), do: old
  defp kept(old, {:files, files}), do: Enum.reject(old, &(file(&1["at"]) in files))

  defp kept(old, {:entries, entries}),
    do: Enum.reject(old, fn entry -> Enum.any?(entries, &(Map.take(entry, Map.keys(&1)) == &1)) end)

  defp entries(failures, "test"),
    do: for(%{kind: "test", at: at} <- failures, is_binary(at), at =~ ~r/\.exs?:\d+$/, do: %{"at" => at})

  defp entries(failures, "zig") do
    for %{kind: kind, name: name} = f <- failures,
        kind in ["test", "crash"],
        is_binary(name),
        not is_binary(f[:at]) or f.at =~ ~r/\.zig(:\d+)?$/,
        do: Map.reject(%{"name" => name, "at" => f[:at]}, fn {_k, v} -> is_nil(v) end)
  end

  defp entries(failures, "e2e"), do: for(%{kind: "e2e", name: name} <- failures, do: %{"name" => name})

  defp file(nil), do: nil
  defp file(at), do: String.replace(at, ~r/(:\d+)+$/, "")
end
