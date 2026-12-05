defmodule Menard.Hook.Session do
  @moduledoc """
  A hook session's state files under the temp directory, what the session has been told, and the
  sweep of what old sessions left.
  """

  alias Menard.Piped
  alias Menard.Scripts

  @doc "The file holding the directory session `session` last stood in."
  @spec cwd_path(String.t(), String.t()) :: String.t()
  def cwd_path(state, session), do: Path.join(state, "menard-cwd-#{session}")

  @doc """
  The id the session of harness `pid` has now: its hooks record it at each call, as `/clear`
  changes it under a connection that keeps the one it was started with. `env` is the connection's
  (`Menard.session_env/1`'s map); with no record it is the id that env says.
  """
  @spec current(%{optional(String.t()) => String.t()}, String.t()) :: String.t() | nil
  def current(env, state \\ System.tmp_dir!()) do
    with pid when is_binary(pid) <- env["MENARD_HARNESS_PID"],
         {:ok, id} <- File.read(harness_path(state, safe(pid))),
         id when id != "" <- safe(id) do
      id
    else
      _ -> env["CLAUDE_CODE_SESSION_ID"]
    end
  end

  @doc "Records `hook`'s session id as the one its harness (`MENARD_HARNESS_PID`) is on."
  @spec record(map()) :: :ok
  def record(hook) do
    pid = Menard.session_env("MENARD_HARNESS_PID")

    if is_binary(pid) and hook.session != "none",
      do: File.write(harness_path(hook.state, safe(pid)), hook.session)

    :ok
  end

  @doc "The mark that says menard's bin/ is on this session's PATH."
  @spec path_mark(map()) :: String.t()
  def path_mark(hook), do: Path.join(hook.state, "menard-path-#{hook.session}")

  # A session's first refusal carries what is so in it. A session that started before the plugin
  # was enabled under it never heard the start-of-session text, and a resumed one is taken to have
  # it from its start
  @doc "`why`, with what is so in this session added when it has not been said yet."
  @spec told(map(), String.t()) :: String.t()
  def told(hook, why) do
    path = told_path(hook)

    if File.exists?(path) do
      why
    else
      File.write!(path, "")
      why <> "\n\nWhat is so in this session, said once: " <> upfront(hook)
    end
  end

  @doc "The mark that says this session has been told what is so in it."
  @spec told_path(map()) :: String.t()
  def told_path(hook), do: Path.join(hook.state, "menard-told-#{hook.session}")

  @doc "What is so in a session, said before its first call."
  @spec upfront(map()) :: String.t()
  def upfront(hook), do: Scripts.upfront(menard(hook)) <> "\n\n" <> Piped.upfront(menard(hook))

  # by its path, or `menard` where this session's PATH has it (`on_path/1`)
  @doc "How a text names menard: `menard` where the session's PATH has it, else its path."
  @spec menard(map()) :: String.t()
  def menard(hook), do: if(File.exists?(path_mark(hook)), do: "menard", else: Menard.bin())

  # What a week-old session left: its marks and reads, and a project's run logs. Once a day: each
  # start stat'ed every run log there was, thousands, through the VM's one file server
  @doc "Removes what week-old sessions left in `state` and in the run logs, at most once a day."
  @spec sweep(String.t()) :: :ok | nil
  def sweep(state) do
    swept = Path.join(state, "menard-swept")
    day_ago = System.os_time(:second) - 24 * 3600

    unless match?({:ok, %{mtime: m}} when m > day_ago, File.stat(swept, time: :posix)) do
      File.write!(swept, "")
      sweep_week_old(state)
    end
  end

  @doc "The file holding the digest of `file` as this agent last read it."
  @spec read_path(map(), String.t()) :: String.t()
  def read_path(hook, file),
    do: session_file(hook, "read-" <> Base.encode16(:crypto.hash(:md5, hook.agent <> file)))

  @doc "The file holding this call's lint notes until the session's next answer."
  @spec pending_path(map()) :: String.t()
  def pending_path(hook), do: Path.join(hook.state, "menard-pending-#{hook.session}-#{hook.call}")

  @doc "This call's mark, written before a shell command runs."
  @spec mark(map()) :: String.t()
  def mark(hook), do: session_file(hook, "format") <> "-" <> hook.call

  @doc "The state file `name` of this session."
  @spec session_file(map(), String.t()) :: String.t()
  def session_file(hook, name), do: Path.join(hook.state, "menard-#{name}-#{hook.session}")

  @doc "`id` with every character a file name should not carry removed."
  @spec safe(String.t()) :: String.t()
  def safe(id), do: String.replace(id, ~r/[^A-Za-z0-9_-]/, "")

  defp sweep_week_old(state) do
    week_ago = System.os_time(:second) - 7 * 24 * 3600
    old? = fn path -> match?({:ok, %{mtime: m}} when m < week_ago, File.stat(path, time: :posix)) end

    for file <- Path.wildcard(Path.join(state, "menard-*")),
        File.regular?(file),
        old?.(file),
        do: File.rm(file)

    for logs <- Path.wildcard(Path.join(Menard.log_dir(), "*")),
        File.dir?(logs),
        Enum.all?([logs | Path.wildcard(Path.join(logs, "*"))], old?),
        do: File.rm_rf(logs)
  end

  defp harness_path(state, pid), do: Path.join(state, "menard-harness-#{pid}")
end
