defmodule Menard.Test.Checkout do
  @moduledoc false
  # A copy of this checkout for bin/menard to build and break in: the bin_copy tests, one module
  # each so their cold compiles run beside each other.
  import ExUnit.Assertions, only: [flunk: 1]

  @root Path.expand("../..", __DIR__)

  # this checkout's tracked files, its deps and its dev build, at DIR/NAME (a path under DIR)
  def checkout_copy!(dir, name \\ "menard") do
    copy = tracked_copy!(dir, name)

    # one OS process each, not File.cp_r!: thousands of files through the VM's one file server,
    # four copies at once, stalled every other test's File.cwd!/File.regular? for a minute
    File.mkdir_p!(Path.join(copy, "_build"))
    cp_a!(Path.join(@root, "deps"), Path.join(copy, "deps"))
    dev = Path.join(@root, "_build/dev")

    # a gate's worktree runs the test env and may carry no dev build: compile one in the copy
    if File.dir?(dev), do: copy_dev!(dev, Path.join(copy, "_build/dev")), else: compile_dev!(copy)
    rehome_build!(copy, @root)
    copy
  end

  # a copy of the built install FROM at TO, a second plugin version beside the first: a plain
  # `cp -a` is a move to mix, and the copy's first verb recompiled menard and its deps
  def install_copy!(from, to) do
    cp_a!(from, to)
    rehome_build!(to, from)
    to
  end

  # this checkout's tracked files alone, a fresh install's, at DIR/NAME
  def tracked_copy!(dir, name) do
    copy = Path.join(dir, name)
    {files, 0} = System.cmd("git", ["-C", @root, "ls-files"])

    for f <- String.split(files, "\n", trim: true) do
      File.mkdir_p!(Path.dirname(Path.join(copy, f)))
      src = Path.join(@root, f)

      # a tracked symlink is a link in the copy too (eval's desk-tdd links desk's dirs: cp! refuses one)
      case File.read_link(src) do
        {:ok, target} -> File.ln_s!(target, Path.join(copy, f))
        {:error, _} -> copy_tracked!(src, Path.join(copy, f), f)
      end
    end

    copy
  end

  # a tracked file not there: a rebase or checkout in flight in this checkout (a second session's)
  # rewrites files one by one. Named, not a bare :enoent at the copy's first verb
  defp copy_tracked!(src, dest, f) do
    case File.cp(src, dest) do
      :ok ->
        # bin/menard calls a build stale when a source is newer than its manifest
        File.touch!(dest, File.stat!(src, time: :posix).mtime)

      {:error, why} ->
        flunk(
          "#{f} is tracked and could not be copied (#{why}): a git operation rewriting this checkout while the suite runs?"
        )
    end
  end

  defp cp_a!(src, dest) do
    case System.cmd("cp", ["-a", src, dest], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, status} -> flunk("cp -a #{src} #{dest} exited #{status}: #{out}")
    end
  end

  defp compile_dev!(copy) do
    case System.cmd("mix", ["compile"], cd: copy, env: [{"MIX_ENV", "dev"}], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, status} -> flunk("MIX_ENV=dev mix compile in #{copy} exited #{status}: #{out}")
    end
  end

  # mix's manifest records the directory it built in and rebuilds every file when it finds the
  # project anywhere else (91 files and the deps' cold compile, 13 s of CPU a copy); bin/menard's
  # `.menard-built-at` says the same. Both name the copy, so its first verb finds a built project
  defp rehome_build!(copy, from) do
    manifest = Path.join(copy, "_build/dev/lib/menard/.mix/compile.elixir")

    if File.regular?(manifest) do
      rehomed =
        manifest
        |> File.read!()
        |> :erlang.binary_to_term()
        |> Tuple.to_list()
        |> Enum.map(fn
          ^from -> copy
          other -> other
        end)
        |> List.to_tuple()

      # the manifest keeps its time: a copy of a checkout with unbuilt edits stays stale to bin/menard
      mtime = File.stat!(manifest, time: :posix).mtime
      File.write!(manifest, :erlang.term_to_binary(rehomed, [:compressed]))
      File.touch!(manifest, mtime)

      build = Path.join(copy, "_build/dev")
      File.write!(Path.join(build, ".menard-built-at"), copy)

      libs = for lib <- Path.wildcard(Path.join(build, "lib/*/ebin")), do: Path.relative_to(lib, copy)
      File.write!(Path.join(build, ".menard-built-libs"), Enum.map_join(Enum.sort(libs), &"#{&1}\n"))
    end
  end

  # without bin/menard's `.menard-last-ebin.PID`: a build running in this checkout makes and removes
  # it, and `cp -a` of a file that vanished mid-copy exits 1
  defp copy_dev!(dev, dest) do
    File.mkdir_p!(dest)

    for entry <- File.ls!(dev), not String.starts_with?(entry, ".menard-last-ebin.") do
      cp_a!(Path.join(dev, entry), Path.join(dest, entry))
    end
  end
end
