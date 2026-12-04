defmodule Menard.Run.Again do
  @moduledoc """
  `run again`: what the checkout's last runs left failing, rerun and nothing else. Every `test`,
  `check` and `e2e` run remembers its failures per kind (`test`: ExUnit tests by `file:line`, `zig`:
  Zig tests by name, `e2e`: sections by name); `plan/2` turns them into the runs that repeat
  exactly those, and `settle/3` forgets the ones that passed.
  """

  alias Menard.Run.Again.Memory

  @narrowing ~w(--only --stale --test-filter --exclude --include)

  @doc """
  Remembers what `reply`, the answer of `verb` with `args` in `dir`, failed, for the kinds that
  run covered: a whole run replaces its kinds, a run that names files replaces those files'
  entries, a run narrowed by a flag only adds.
  """
  @spec remember(String.t(), String.t(), [String.t()], map()) :: :ok
  def remember(dir, verb, args, reply) when verb in ~w(test check e2e) do
    failures = reply[:failures] || []

    new =
      Enum.reduce(scopes(verb, args), Memory.read(dir), fn {kind, scope}, memory ->
        kept = kept(Map.get(memory, kind, []), scope)
        Map.put(memory, kind, Enum.uniq(kept ++ entries(failures, kind)))
      end)

    Memory.write(dir, new)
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

  @doc "Forgets what `calls` ran and `replies` (their answers, in order) show passing; a queued run, with no answer yet, keeps its entries."
  @spec settle(String.t(), [{String.t(), [String.t()]}], [map()]) :: :ok
  def settle(dir, calls, replies) do
    memory =
      calls
      |> Enum.zip(replies)
      |> Enum.reject(fn {_call, reply} -> reply[:queued] end)
      |> Enum.reduce(Memory.read(dir), fn {{verb, args}, reply}, memory ->
        Enum.reduce(ran(verb, args), memory, fn {kind, ran}, memory ->
          failing = entries(reply[:failures] || [], kind)
          Map.update(memory, kind, [], &(&1 -- (ran -- failing)))
        end)
      end)

    Memory.write(dir, memory)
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

  # what a run of `verb` with `args` covers of each kind
  defp scopes("e2e", args), do: [{"e2e", if("--only" in args, do: :none, else: :all)}]
  defp scopes("check", _args), do: [{"test", :all}, {"zig", :all}]

  defp scopes("test", args) do
    files = args |> Enum.filter(&(&1 =~ ~r/\.(exs?|zig)(:\d+)*$/)) |> Enum.map(&file/1)
    {zig, ex} = Enum.split_with(files, &String.ends_with?(&1, ".zig"))

    cond do
      files != [] -> for {kind, fs} <- [{"test", ex}, {"zig", zig}], fs != [], do: {kind, {:files, fs}}
      Enum.any?(args, &(&1 in @narrowing)) -> [{"test", :none}, {"zig", :none}]
      true -> [{"test", :all}, {"zig", :all}]
    end
  end

  # what a call `again` made covers exactly
  defp ran("test", args) do
    {zig, rest} = Enum.split_with(args, &(&1 =~ ~r/\.zig(:\d+)*$/))
    ex = Enum.filter(rest, &(&1 =~ ~r/\.exs?(:\d+)*$/))

    cond do
      ex != [] -> [{"test", Enum.map(ex, &%{"at" => &1})}]
      zig != [] -> [{"zig", Enum.map(zig, &%{"at" => &1})}]
      true -> []
    end ++ filtered(args)
  end

  defp ran("e2e", ["--only", "^(" <> rest]) do
    names = rest |> String.trim_trailing(")$") |> String.split("|") |> Enum.map(&%{"name" => unescape(&1)})
    [{"e2e", names}]
  end

  defp ran(_verb, _args), do: []

  defp filtered(["--test-filter", name | _]), do: [{"zig", [%{"name" => name}]}]
  defp filtered(_args), do: []

  defp unescape(text), do: String.replace(text, ~r/\\(.)/, "\\1")

  defp kept(_old, :all), do: []
  defp kept(old, :none), do: old
  defp kept(old, {:files, files}), do: Enum.reject(old, &(file(&1["at"]) in files))

  defp entries(failures, "test"),
    do: for(%{kind: "test", at: at} <- failures, is_binary(at), at =~ ~r/\.exs?:\d+$/, do: %{"at" => at})

  defp entries(failures, "zig") do
    for %{kind: "test", name: name} = f <- failures,
        is_binary(name),
        not is_binary(f[:at]) or f.at =~ ~r/\.zig(:\d+)?$/,
        do: Map.reject(%{"name" => name, "at" => f[:at]}, fn {_k, v} -> is_nil(v) end)
  end

  defp entries(failures, "e2e"), do: for(%{kind: "e2e", name: name} <- failures, do: %{"name" => name})

  defp file(nil), do: nil
  defp file(at), do: String.replace(at, ~r/(:\d+)+$/, "")
end
