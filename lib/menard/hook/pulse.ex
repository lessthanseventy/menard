defmodule Menard.Hook.Pulse do
  @moduledoc """
  What a session did, one JSON line per event appended to `<session>.menard` in the sessions
  directory, beside the record arena's hook keeps there: each edit, each test run with its count
  and first failure, each call the hook refused. `say` is the short line a running row shows.
  menard knows nothing of tickets: a reader finds the session by its record's pane.
  """

  alias Menard.Verbs.Noun

  @keep 100
  @cap 64 * 1024

  @doc "The sessions directory: `config :menard, :pulse_dir`, else `$XDG_RUNTIME_DIR/sessions`, or nil."
  @spec dir() :: String.t() | nil
  def dir do
    case {Application.get_env(:menard, :pulse_dir), System.get_env("XDG_RUNTIME_DIR")} do
      {dir, _} when is_binary(dir) -> dir
      {nil, runtime} when runtime not in [nil, ""] -> Path.join(runtime, "sessions")
      _ -> nil
    end
  end

  @doc """
  Appends what `hook`'s call did, answered `answer`, to its session's file. Only where the sessions
  directory already is: menard does not make it, so a machine with no reader gets no files.
  """
  @spec note(map(), term()) :: :ok
  def note(hook, answer) do
    with dir when is_binary(dir) <- hook.pulse,
         true <- hook.session != "none" and File.dir?(dir),
         %{} = event <- event(hook, answer) do
      line = Map.merge(%{v: 1, at: System.os_time(:second)}, event)
      append(path(dir, hook.session), line |> Map.reject(fn {_, v} -> is_nil(v) end) |> JSON.encode!())
    end

    :ok
  end

  @doc """
  A run's start, as a `kind: "run"` line: `run`'s number, what it runs and when it started. A run is
  told by its number, so the line a run ends with (`ended/4`) is found by it. `in_dir` replaces
  `dir/0`.
  """
  @spec started(String.t() | nil, String.t() | integer(), String.t() | nil, String.t() | nil) :: :ok
  def started(session, run, what, in_dir \\ nil) do
    now = System.os_time(:second)
    run_line(session, run, %{target: what || "run", started_at: now}, in_dir)
  end

  @doc """
  A run's end, the same number with `ended_at` and its `result`: `green` or `red` from the run's JSON
  answer `json`, `cancelled` when it says so.
  """
  @spec ended(String.t() | nil, String.t() | integer(), String.t(), String.t() | nil) :: :ok
  def ended(session, run, json, in_dir \\ nil) do
    now = System.os_time(:second)
    run_line(session, run, %{ended_at: now, result: result(json)}, in_dir)
  end

  @doc "The file a session's run lines go to, `\"\"` where there is no sessions directory or no session."
  @spec feed(String.t() | nil, String.t() | nil) :: String.t()
  def feed(session, in_dir \\ nil) do
    with dir when is_binary(dir) <- in_dir || dir(),
         true <- is_binary(session) and session != "none" and File.dir?(dir) do
      path(dir, session)
    else
      _ -> ""
    end
  end

  @doc "Removes session `session`'s file, at its end."
  @spec forget(String.t() | nil, String.t()) :: :ok
  def forget(dir, session) do
    if is_binary(dir), do: File.rm(path(dir, session))
    :ok
  end

  defp path(dir, session), do: Path.join(dir, session <> ".menard")

  defp event(hook, {:deny, why}) do
    [first | _] = String.split(why, "\n", parts: 2)
    %{kind: "refused", tool: hook.tool, say: cut("refused #{hook.tool}: #{first}")}
  end

  defp event(%{event: "PreToolUse"}, _answer), do: nil

  defp event(%{tool: tool} = hook, _answer) when tool in ~w(Edit MultiEdit Write),
    do: edited([hook.input["file_path"]])

  defp event(%{tool: "Bash"} = hook, _answer) do
    if test_run?(hook.input["command"] || ""), do: ran(text(hook.reply) <> "\n" <> (hook.error || ""))
  end

  defp event(%{tool: "mcp__plugin_menard_menard__" <> noun} = hook, _answer) do
    cond do
      noun == "run" and hook.input["verb"] in ~w(test check) -> ran(text(hook.reply))
      noun in Noun.writing() and hook.input["verb"] not in ~w(get list refs) -> edited(written(hook.input))
      true -> nil
    end
  end

  defp event(_hook, _answer), do: nil

  defp test_run?(command), do: command =~ ~r{(^|[\s/;&|])menard(\s+--frozen)?\s+run\s+(test|check)\b}

  defp written(input) do
    edits = for %{"file" => file} <- List.wrap(input["edits"]), do: file
    [input["file"], input["to"] | List.wrap(input["files"])] ++ edits
  end

  defp edited(files) do
    case files |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] ->
        nil

      [one | rest] ->
        %{kind: "edit", files: [one | rest], say: cut("edited #{Path.basename(one)}#{more(rest)}")}
    end
  end

  defp more([]), do: ""
  defp more(rest), do: " +#{length(rest)}"

  # the run's reply is its last line that is a JSON object with `ok`: a failed shell command's
  # error starts with the harness's own `Exit code 1`
  defp ran(text) do
    text
    |> String.split("\n")
    |> Enum.reverse()
    |> Enum.find_value(fn line ->
      case JSON.decode(String.trim(line)) do
        {:ok, %{"ok" => ok} = reply} when is_boolean(ok) -> reply
        _ -> nil
      end
    end)
    |> tested()
  end

  defp tested(nil), do: nil

  defp tested(reply) do
    at = Enum.find_value(List.wrap(reply["failures"]), &(is_map(&1) and &1["at"]))
    failed = reply["failed"] || 0
    say = said(reply["ok"], reply["tests"], failed) <> if(at, do: ": " <> Path.basename(at), else: "")
    %{kind: "test", ok: reply["ok"], tests: reply["tests"], failed: failed, at: at, say: cut(say)}
  end

  defp said(true, tests, _failed) when is_integer(tests), do: "tests green, #{tests}"
  defp said(true, _tests, _failed), do: "run green"
  defp said(false, tests, failed) when is_integer(tests), do: "tests red, #{failed} of #{tests}"
  defp said(false, _tests, _failed), do: "run red"

  defp text(%{"stdout" => out}) when is_binary(out), do: out
  defp text(list) when is_list(list), do: Enum.map_join(list, "\n", &((is_map(&1) and &1["text"]) || ""))
  defp text(text) when is_binary(text), do: text
  defp text(_none), do: ""

  defp cut(text) do
    if String.length(text) <= 72,
      do: text,
      else: String.replace(String.slice(text, 0, 71), ~r/\s+\S*$/, "") <> "…"
  end

  defp append(path, line) do
    case File.stat(path) do
      {:ok, %{size: size}} when size > @cap ->
        with {:ok, text} <- File.read(path) do
          kept = text |> String.split("\n", trim: true) |> Enum.take(1 - @keep)
          File.write(path, Enum.map(kept ++ [line], &(&1 <> "\n")))
        end

      _ ->
        File.write(path, line <> "\n", [:append])
    end
  end

  defp result(json) do
    case JSON.decode(json) do
      {:ok, %{"cancelled" => true}} -> "cancelled"
      {:ok, %{"ok" => true}} -> "green"
      _ -> "red"
    end
  end

  defp run_line(session, run, fields, in_dir) do
    with dir when is_binary(dir) <- in_dir || dir(),
         true <- is_binary(session) and session != "none" and File.dir?(dir) do
      line = Map.merge(%{v: 1, at: System.os_time(:second), kind: "run", id: to_int(run)}, fields)
      append(path(dir, session), JSON.encode!(line))
    end

    :ok
  end

  defp to_int(n) when is_integer(n), do: n
  defp to_int(n), do: String.to_integer(n)
end
