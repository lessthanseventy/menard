defmodule Menard.Run.Last do
  @moduledoc """
  The last run of a checkout, kept in menard's log directory so it outlives the session that
  started it: its verb and args, the tree it ran on, and its reply, or that it is still running.
  `run last` answers it (`answer/2`).
  """

  @doc "Records that `verb` with `args` has started in `dir`, on the tree as it is now."
  @spec start(String.t(), String.t(), [String.t()]) :: :ok
  def start(dir, verb, args) do
    write(dir, %{
      "of" => Enum.join([verb | args], " "),
      "tree" => tree(dir),
      "state" => "running",
      "pid" => System.pid(),
      "started_at" => System.os_time(:second)
    })
  end

  @doc "Records `reply` as what the run begun by `start/3` answered, on the tree it ended on."
  @spec finish(String.t(), String.t(), [String.t()], map()) :: :ok
  def finish(dir, verb, args, reply) do
    write(dir, %{
      "of" => Enum.join([verb | args], " "),
      "tree" => tree(dir),
      "state" => "done",
      "reply" => reply
    })
  end

  @doc """
  What `dir`'s last run says now: its stored reply (with `of`) when the tree is unchanged since it
  started; `running: true` while it goes on (its process is alive); `stale` when the tree changed
  or the run's process died without an answer; `none` when nothing was run.
  """
  @spec answer(String.t(), boolean()) :: map()
  def answer(dir, wait? \\ false) do
    case read(dir) do
      nil ->
        error("no run has been recorded for this checkout")

      %{"state" => "running"} = saved ->
        cond do
          not alive?(saved["pid"]) -> error("the run `#{saved["of"]}` died without an answer")
          wait? -> Process.sleep(250) && answer(dir, true)
          true -> %{ok: false, v: 1, running: true, of: saved["of"], pid: saved["pid"]}
        end

      %{"reply" => reply, "tree" => tree, "of" => of} ->
        if tree == tree(dir) do
          reply |> Map.put("of", of) |> Map.put_new("v", 1)
        else
          error("stale: the tree changed since `#{of}` ran", of: of, was_ok: reply["ok"])
        end
    end
  end

  defp error(message, extra \\ []),
    do: Map.merge(%{ok: false, v: 1, failures: [%{kind: "error", message: message}]}, Map.new(extra))

  defp alive?(pid) when is_binary(pid), do: File.exists?("/proc/" <> pid)
  defp alive?(_pid), do: false

  # HEAD, the diff against it and the content of every untracked file: the same tree gives the same
  # string, any edit, however small, another.
  defp tree(dir) do
    head = git(dir, ["rev-parse", "HEAD"])
    diff = git(dir, ["diff", "HEAD", "--binary"])

    untracked =
      dir |> git(["ls-files", "--others", "--exclude-standard", "-z"]) |> String.split("\0", trim: true)

    contents =
      Enum.map(untracked, fn file ->
        [file, ":", hash(File.read(Path.join(toplevel(dir), file)))]
      end)

    hash([head, diff | contents])
  end

  defp hash({:ok, data}), do: hash(data)
  defp hash({:error, reason}), do: to_string(reason)
  defp hash(data), do: :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower)

  defp git(dir, args) do
    case System.cmd("git", ["-C", dir | args], stderr_to_stdout: true) do
      {out, 0} -> out
      _ -> ""
    end
  end

  defp toplevel(dir), do: dir |> git(["rev-parse", "--show-toplevel"]) |> String.trim()

  defp read(dir) do
    with {:ok, text} <- File.read(path(dir)),
         {:ok, %{} = saved} <- JSON.decode(text),
         do: saved,
         else: (_ -> nil)
  end

  defp write(dir, saved) do
    File.mkdir_p!(Path.dirname(path(dir)))
    File.write!(path(dir), JSON.encode!(saved))
  end

  defp path(dir) do
    root =
      case toplevel(dir) do
        "" -> Path.expand(dir)
        top -> top
      end

    hash = :md5 |> :crypto.hash(root) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    Path.join([Menard.log_dir(), "last", hash <> ".json"])
  end
end
