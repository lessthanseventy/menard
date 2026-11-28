defmodule Menard.WriteReplyTest do
  use ExUnit.Case, async: true

  alias Menard
  alias Mix.Tasks.Menard.Clause
  alias Mix.Tasks.Menard.Rename

  @moduletag :tmp_dir

  defp keep_fresh(lock) do
    File.touch!(lock)

    receive do
      :stop -> :ok
    after
      100 -> keep_fresh(lock)
    end
  end

  defp write_file(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  test "a byte that is not UTF-8 is written as its \\xNN, and the reply still answers" do
    reply = %{ok: false, failures: [%{message: "expected a" <> <<0xFF>> <> "é", left: {<<0xC3>>}}]}

    assert JSON.decode!(Menard.encode(reply)) == %{
             "ok" => false,
             "failures" => [%{"message" => "expected a\\xFFé", "left" => ["\\xC3"]}]
           }
  end

  test "a reply is written what-happened first and hash last: a reader of its first 60 characters saw only the hash" do
    json =
      Menard.encode(%{
        version: "sha256:abc",
        file: "/a/b.ex",
        stages: [%{stage: :patch, hunks: []}],
        did: "replace go/1"
      })

    assert json ==
             ~s({"did":"replace go/1","stages":[{"hunks":[],"stage":"patch"}],"file":"/a/b.ex","version":"sha256:abc"})

    assert JSON.decode!(Menard.encode(%{log: "l", failures: [], ok: false, tests: 3})) == %{
             "log" => "l",
             "failures" => [],
             "ok" => false,
             "tests" => 3
           }

    assert Menard.encode(%{log: "l", failures: [], ok: false, tests: 3}) =~
             ~r/^\{"ok":false,"tests":3,"failures"/
  end

  describe "Menard.write/3 — the staged reply" do
    test "returns the reply shape: did, file, version, stages", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), "defmodule Host.MixProject do\n  use Mix.Project\nend\n")
      file = write_file(dir, "a.ex", "defmodule A do\n  def go, do: :a\nend\n")
      original = File.read!(file)

      patched = String.replace(original, ":a", ":b")

      assert {:ok, reply} = Menard.write(file, patched, did: "replace go/1 `:a` in a.ex")
      assert reply.did == "replace go/1 `:a` in a.ex"
      assert reply.file == file
      assert String.starts_with?(reply.version, "sha256:")
      # :formatter and :plugins follow only where they changed something
      assert [:patch] = Enum.map(reply.stages, & &1.stage)

      # where the caller's code went, and how many lines: not the code said back
      assert hd(reply.stages).hunks == [%{start: 2, removed: 1, added: 1}]
    end

    test "the version is the sha256 of the file on disk after the write", %{tmp_dir: dir} do
      file = write_file(dir, "b.ex", "defmodule B do\n  def go, do: :a\nend\n")
      patched = String.replace(File.read!(file), ":a", ":b")

      assert {:ok, reply} = Menard.write(file, patched)
      disk = File.read!(file)
      expected = "sha256:" <> binary_part(Base.encode16(:crypto.hash(:sha256, disk), case: :lower), 0, 12)
      assert reply.version == expected
    end

    test "the file on disk is the patched content (no formatter in a dir with no mix.exs)", %{tmp_dir: dir} do
      file = write_file(dir, "c.ex", "defmodule C do\n  def go, do: :a\nend\n")
      patched = String.replace(File.read!(file), ":a", ":b")

      assert {:ok, _reply} = Menard.write(file, patched)
      assert File.read!(file) == patched
    end

    test "a file its project's .formatter.exs inputs leave out is written as it is, and the reply says so",
         %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), "defmodule Host.MixProject do\n  use Mix.Project\nend\n")
      File.write!(Path.join(dir, ".formatter.exs"), "[inputs: [\"lib/**/*.ex\"]]")
      File.mkdir_p!(Path.join(dir, "lib"))
      File.mkdir_p!(Path.join(dir, "bench"))
      wide = "defmodule W do\n  def   go, do: :a\nend\n"
      outside = write_file(dir, "bench/w.exs", wide)
      inside = write_file(dir, "lib/w.ex", wide)

      assert {:ok, reply} = Menard.write(outside, String.replace(wide, ":a", ":b"))
      assert File.read!(outside) == "defmodule W do\n  def   go, do: :b\nend\n"
      assert reply.unformatted =~ "not formatted"

      assert {:ok, reply} = Menard.write(inside, String.replace(wide, ":a", ":b"))
      assert File.read!(inside) == "defmodule W do\n  def go, do: :b\nend\n"
      refute Map.has_key?(reply, :unformatted)
    end

    test "a .formatter.exs that does not evaluate is said, not taken for one that leaves the file out",
         %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), "defmodule Host.MixProject do\n  use Mix.Project\nend\n")
      File.write!(Path.join(dir, ".formatter.exs"), ~s|raise "boom in the formatter file"|)
      wide = "defmodule W do\n  def   go, do: :a\nend\n"
      file = write_file(dir, "w.ex", wide)

      assert {:ok, reply} = Menard.write(file, String.replace(wide, ":a", ":b"))
      assert File.read!(file) == "defmodule W do\n  def   go, do: :b\nend\n"
      assert reply.unformatted =~ "boom in the formatter file"
      refute reply.unformatted =~ "no project"
    end

    test "a subdirectory's .formatter.exs that does not evaluate is said too", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), "defmodule Host.MixProject do\n  use Mix.Project\nend\n")

      File.write!(
        Path.join(dir, ".formatter.exs"),
        ~s|[inputs: ["lib/**/*.ex"], subdirectories: ["priv/*/migrations"]]|
      )

      File.mkdir_p!(Path.join(dir, "priv/repo/migrations"))

      File.write!(
        Path.join(dir, "priv/repo/migrations/.formatter.exs"),
        ~s|raise "boom in the sub formatter"|
      )

      wide = "defmodule W do\n  def   go, do: :a\nend\n"
      file = write_file(dir, "priv/repo/migrations/w.exs", wide)

      assert {:ok, reply} = Menard.write(file, String.replace(wide, ":a", ":b"))
      assert File.read!(file) == "defmodule W do\n  def   go, do: :b\nend\n"
      assert reply.unformatted =~ "priv/repo/migrations/.formatter.exs: boom in the sub formatter"
      refute reply.unformatted =~ "no project"
    end

    test "a file with no mix project above it is written as it is" do
      # under the system's temp directory: this repo's own mix.exs is above tmp_dir
      alone =
        Path.join(System.tmp_dir!(), "menard-alone-#{System.pid()}-#{System.unique_integer([:positive])}")

      File.mkdir_p!(alone)
      on_exit(fn -> File.rm_rf!(alone) end)
      file = write_file(alone, "w.exs", "defmodule W do\n  def   go, do: :a\nend\n")

      assert {:ok, reply} = Menard.write(file, "defmodule W do\n  def   go, do: :b\nend\n")
      assert File.read!(file) == "defmodule W do\n  def   go, do: :b\nend\n"
      assert reply.unformatted =~ "not formatted"
    end

    test "the formatter stage is left out when nothing is reformatted", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), "defmodule Host.MixProject do\n  use Mix.Project\nend\n")
      file = write_file(dir, "d.ex", "defmodule D do\n  def go, do: :a\nend\n")
      patched = String.replace(File.read!(file), ":a", ":b")

      assert {:ok, reply} = Menard.write(file, patched)
      refute Enum.find(reply.stages, &(&1.stage == :formatter))
    end

    test "a parse error is refused and the file is untouched", %{tmp_dir: dir} do
      file = write_file(dir, "e.ex", "defmodule E do\n  def go, do: :a\nend\n")
      before = File.read!(file)

      assert {:error, reason} = Menard.write(file, "defmodule E do\n  def go, do:\nend\n")
      assert reason =~ "refusing to write"
      assert File.read!(file) == before
    end

    test "a new file: the patch stage shows all lines as added", %{tmp_dir: dir} do
      file = Path.join(dir, "new.ex")
      content = "defmodule New do\n  def go, do: :ok\nend\n"

      assert {:ok, reply} = Menard.write(file, content, did: "write new.ex")
      assert hd(reply.stages).hunks == [%{start: 1, removed: 0, added: 4}]
      assert File.read!(file) == content
    end

    test "checked_write/2 still works (the thin wrapper)", %{tmp_dir: dir} do
      file = write_file(dir, "f.ex", "defmodule F do\n  def go, do: :a\nend\n")
      patched = String.replace(File.read!(file), ":a", ":b")

      assert :ok = Menard.checked_write(file, patched)
      assert File.read!(file) == patched
    end

    test "says the file needs no read back: its stages are every change", %{tmp_dir: dir} do
      # an Edit gets "no need to Read it back" from Claude Code; a menard write with hunks alone
      # would have files read back after the last edit
      file = write_file(dir, "a.ex", "defmodule A do\n  def go, do: :a\nend\n")
      assert {:ok, reply} = Menard.write(file, String.replace(File.read!(file), ":a", ":b"))
      assert reply.note =~ "no Read needed"
    end
  end

  describe "Menard.write/3 — a version given is a version checked" do
    test "the version from the last reply lets the next edit through", %{tmp_dir: dir} do
      file = write_file(dir, "v1.ex", "defmodule V do\n  def go, do: :a\nend\n")
      {:ok, first} = Menard.write(file, "defmodule V do\n  def go, do: :b\nend\n")

      assert {:ok, _} = Menard.write(file, "defmodule V do\n  def go, do: :c\nend\n", version: first.version)
      assert File.read!(file) =~ ":c"
    end

    test "an edit against a version the file no longer has is refused, with what changed since", %{
      tmp_dir: dir
    } do
      file = write_file(dir, "v2.ex", "defmodule V do\n  def go, do: :a\n  def other, do: 1\nend\n")
      {:ok, mine} = Menard.write(file, "defmodule V do\n  def go, do: :b\n  def other, do: 1\nend\n")

      # another session edits the file after my last reply
      theirs = "defmodule V do\n  def go, do: :b\n  def other, do: 2\nend\n"
      File.write!(file, theirs)

      assert {:error, message} =
               Menard.write(file, "defmodule V do\n  def go, do: :c\n  def other, do: 1\nend\n",
                 version: mine.version
               )

      assert message =~ "stale"
      assert message =~ "def other, do: 2"
      assert File.read!(file) == theirs
    end

    test "a writer that lands between the check and the write is not overwritten", %{tmp_dir: dir} do
      file = write_file(dir, "v4.ex", "defmodule V do\n  def go, do: :a\nend\n")
      {:ok, mine} = Menard.write(file, File.read!(file))
      theirs = "defmodule V do\n  def go, do: :z\nend\n"

      # their write holds the lock while mine has already passed the version check and waits
      lock = file <> ".menard-lock"
      File.mkdir!(lock)

      task =
        Task.async(fn ->
          Menard.write(file, "defmodule V do\n  def go, do: :c\nend\n", version: mine.version)
        end)

      Process.sleep(200)
      File.write!(file, theirs)
      File.rmdir!(lock)

      assert {:error, message} = Task.await(task)
      assert message =~ "stale"
      assert File.read!(file) == theirs
      refute File.exists?(lock)
    end

    test "a killed writer's stale lock is broken within the wait and the write lands", %{tmp_dir: dir} do
      file = write_file(dir, "v5.ex", "defmodule V do\n  def go, do: :a\nend\n")
      lock = file <> ".menard-lock"
      File.mkdir!(lock)
      File.touch!(lock, System.os_time(:second) - 30)

      assert {:ok, _} = Menard.write(file, "defmodule V do\n  def go, do: :c\nend\n")
      assert File.read!(file) =~ ":c"
      refute File.exists?(lock)
      assert Path.wildcard(file <> ".menard-lock.*") == []
    end

    test "writers breaking one stale lock take it one at a time", %{tmp_dir: dir} do
      file = write_file(dir, "v6.ex", "x\n")
      lock = file <> ".menard-lock"
      File.mkdir!(lock)
      File.touch!(lock, System.os_time(:second) - 30)
      {:ok, counter} = Agent.start_link(fn -> {0, 0} end)

      hold = fn ->
        Agent.update(counter, fn {now, max} -> {now + 1, max(max, now + 1)} end)
        Process.sleep(15)
        Agent.update(counter, fn {now, max} -> {now - 1, max} end)
      end

      1..12
      |> Task.async_stream(fn _ -> Menard.locked(file, hold) end, max_concurrency: 12, timeout: 30_000)
      |> Enum.each(fn {:ok, result} -> assert result == :ok end)

      assert {0, 1} = Agent.get(counter, & &1)
      assert Path.wildcard(file <> ".menard-lock*") == []
    end

    test "a lock whose directory looks old but whose owner is live is not broken", %{tmp_dir: dir} do
      file = write_file(dir, "v9.ex", "x\n")
      lock = file <> ".menard-lock"
      owner = Path.join(lock, "owner.live")
      File.mkdir!(lock)
      File.touch!(lock, System.os_time(:second) - 30)
      File.write!(owner, "")
      keeper = Task.async(fn -> keep_fresh(owner) end)

      assert {:error, message} = Menard.locked(file, fn -> flunk("ran without the lock") end, stale_ms: 1000)
      assert message =~ "held by another writer"
      assert File.exists?(owner)

      send(keeper.pid, :stop)
      Task.await(keeper)
    end

    test "writers breaking a killed writer's stale token file take it one at a time", %{tmp_dir: dir} do
      file = write_file(dir, "v10.ex", "x\n")
      lock = file <> ".menard-lock"
      dead = Path.join(lock, "owner.dead")
      File.mkdir!(lock)
      File.write!(dead, "")
      File.touch!(dead, System.os_time(:second) - 30)
      File.touch!(lock, System.os_time(:second) - 30)

      {:ok, counter} = Agent.start_link(fn -> {0, 0} end)

      hold = fn ->
        Agent.update(counter, fn {now, max} -> {now + 1, max(max, now + 1)} end)
        Process.sleep(15)
        Agent.update(counter, fn {now, max} -> {now - 1, max} end)
      end

      1..16
      |> Task.async_stream(fn _ -> Menard.locked(file, hold) end, max_concurrency: 16, timeout: 30_000)
      |> Enum.each(fn {:ok, result} -> assert result == :ok end)

      assert {0, 1} = Agent.get(counter, & &1)
      assert Path.wildcard(file <> ".menard-lock*") == []
    end

    test "a lock that is no longer the writer's own is left alone on release", %{tmp_dir: dir} do
      file = write_file(dir, "v7.ex", "x\n")
      lock = file <> ".menard-lock"

      Menard.locked(file, fn -> File.write!(Path.join(lock, "owner"), "someone-else") end)

      assert File.read!(Path.join(lock, "owner")) == "someone-else"
    end

    test "a lock kept live past the wait is an error and fun does not run", %{tmp_dir: dir} do
      file = write_file(dir, "v8.ex", "x\n")
      lock = file <> ".menard-lock"
      File.mkdir!(lock)
      keeper = Task.async(fn -> keep_fresh(lock) end)

      assert {:error, message} = Menard.locked(file, fn -> flunk("ran without the lock") end, stale_ms: 1000)
      assert message =~ "held by another writer"

      send(keeper.pid, :stop)
      Task.await(keeper)
    end

    test "force writes over a stale version", %{tmp_dir: dir} do
      file = write_file(dir, "v3.ex", "defmodule V do\n  def go, do: :a\nend\n")
      File.write!(file, "defmodule V do\n  def go, do: :z\nend\n")

      assert {:ok, _} =
               Menard.write(file, "defmodule V do\n  def go, do: :c\nend\n",
                 version: "sha256:0000",
                 force: true
               )

      assert File.read!(file) =~ ":c"
    end

    test "a version menard never handed out is still refused, and says to re-read", %{tmp_dir: dir} do
      file = write_file(dir, "v4.ex", "defmodule V do\n  def go, do: :a\nend\n")

      assert {:error, message} =
               Menard.write(file, "defmodule V do\n  def go, do: :c\nend\n", version: "sha256:0000")

      assert message =~ "re-read"
      assert File.read!(file) =~ ":a"
    end

    test "a kept copy gone mid-prune does not fail the write that kept the next", %{tmp_dir: dir} do
      # another menard pruning the same directory removes a copy between the listing and its stat;
      # a link to nowhere is a copy that listed and will not stat
      kept = Path.join(Menard.cache_dir(), "versions")
      File.mkdir_p!(kept)
      gone = Path.join(kept, "gone-#{System.os_time()}")
      File.ln_s!(Path.join(dir, "nowhere"), gone)
      on_exit(fn -> File.rm(gone) end)

      assert "sha256:" <> _ = Menard.remember("defmodule Gone do\nend\n")
    end

    test "rename and move check every version before writing any file", %{tmp_dir: dir} do
      # rename and move write several files: every version is checked before any file is written
      a = write_file(dir, "ra.ex", "defmodule RA do\n  def old, do: 1\nend\n")
      b = write_file(dir, "rb.ex", "defmodule RB do\n  def go, do: RA.old()\nend\n")
      {:ok, %{version: va}} = Menard.write(a, File.read!(a))
      {:ok, %{version: vb}} = Menard.write(b, File.read!(b))
      assert Menard.check_versions([{a, va}, {b, vb}]) == :ok

      # another session edits b; a rename across both is refused, and neither file is touched
      File.write!(b, "defmodule RB do\n  def go, do: RA.old() + 1\nend\n")

      assert_raise Mix.Error, ~r/stale: .*rb\.ex/, fn ->
        ExUnit.CaptureIO.capture_io(fn ->
          Rename.run([
            "old",
            "new",
            a,
            b,
            "--version",
            "#{a}=#{va}",
            "--version",
            "#{b}=#{vb}"
          ])
        end)
      end

      assert File.read!(a) =~ "def old"
      assert File.read!(b) =~ "RA.old() + 1"

      # a move checks the file it takes the function from
      File.write!(a, "defmodule RA do\n  def old, do: 2\nend\n")
      dest = Path.join(dir, "rc.ex")

      assert_raise Mix.Error, ~r/stale/, fn ->
        ExUnit.CaptureIO.capture_io(fn ->
          Clause.run(["move", a, "old/0", "--to", dest, "--as", "RC", "--version", va])
        end)
      end

      refute File.exists?(dest)
    end

    test "a kept copy older than a week goes when the next is kept, and a newer one stays" do
      kept = Path.join(Menard.cache_dir(), "versions")
      File.mkdir_p!(kept)
      now = System.os_time(:second)
      old = Path.join(kept, "old-#{System.unique_integer([:positive])}")
      recent = Path.join(kept, "recent-#{System.unique_integer([:positive])}")
      File.write!(old, "")
      File.write!(recent, "")
      File.touch!(old, now - 8 * 24 * 3600)
      File.touch!(recent, now - 6 * 24 * 3600)
      on_exit(fn -> Enum.each([old, recent], &File.rm/1) end)

      # once a VM, not on every write
      assert :ok = Menard.prune_versions()
      refute File.exists?(old)
      assert File.exists?(recent)
    end
  end

  describe "clause insert_at at the CLI" do
    test "takes top and bottom", %{tmp_dir: dir} do
      a = write_file(dir, "ia.ex", "defmodule IA do\n  def one, do: 1\n\n  defp helper, do: :h\nend\n")

      ExUnit.CaptureIO.capture_io(fn -> Clause.run(["insert_at", a, "-", "top", "def zero, do: 0"]) end)
      ExUnit.CaptureIO.capture_io(fn -> Clause.run(["insert_at", a, "-", "bottom", "def last, do: 9"]) end)

      assert File.read!(a) =~ "def zero, do: 0\n\n  def one, do: 1"
      assert File.read!(a) =~ "defp helper, do: :h\n\n  def last, do: 9"
    end
  end

  describe "clause move at the CLI" do
    test "answers in JSON, both files' replies, like every other writing verb", %{tmp_dir: dir} do
      a = write_file(dir, "ma.ex", "defmodule MA do\n  def go, do: 1\n\n  def stay, do: 2\nend\n")
      dest = Path.join(dir, "mb.ex")

      out = ExUnit.CaptureIO.capture_io(fn -> Clause.run(["move", a, "go/0", "--to", dest, "--as", "MB"]) end)

      assert %{"created" => "MB", "to" => %{"file" => to, "version" => "sha256:" <> _}, "from" => from} =
               JSON.decode!(out)

      # named from where the CLI was called
      assert Path.expand(to) == dest
      assert Path.expand(from["file"]) == a
    end

    test "with no --to is refused by name, not a stack trace", %{tmp_dir: dir} do
      a = write_file(dir, "mc.ex", "defmodule MC do\n  def go, do: 1\nend\n")

      assert_raise Mix.Error, ~r/clause move needs to/, fn -> Clause.run(["move", a, "go/0"]) end
    end

    @tag :tmp_dir
    test "a long patch is where it went, not the caller's code again", %{tmp_dir: dir} do
      # the caller's own code is not news: a long patch says where it went, not what it was; a
      # formatter that only re-indented says so in a count (a block add of a test came back as 3 KB)
      file = write_file(dir, "w.ex", "defmodule W do\n  def go, do: :a\nend\n")
      body = Enum.map_join(1..8, "", &"    x#{&1} = #{&1}\n")

      patched =
        String.replace(File.read!(file), "  def go, do: :a\n", "  def go do\n" <> body <> "    :a\n  end\n")

      assert {:ok, reply} = Menard.write(file, patched)
      assert [%{start: 2, removed: 1, added: 11}] = hd(reply.stages).hunks
    end

    @tag :tmp_dir
    test "a write says once what it laid out", %{tmp_dir: dir} do
      file = write_file(dir, "m.ex", "defmodule M do\n  def a, do: 1\n\n  def b, do: 2\nend\n")
      patched = String.replace(File.read!(file), "  def b", "  defp h, do: 0\n\n  def b")

      assert {:ok, reply} = Menard.write(file, patched)
      assert reply.moved == ["h/0 to the module's end, below its public functions"]
    end
  end
end
