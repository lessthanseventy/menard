defmodule Menard.WriteAtomicTest do
  # A kill mid-write must leave the old file or the new one, never half of either: the bytes of
  # the old file are not touched, the new ones arrive by rename.
  use ExUnit.Case, async: true

  import Bitwise

  @moduletag :tmp_dir

  test "a write leaves the old file's bytes alone and keeps its mode", %{tmp_dir: dir} do
    file = Path.join(dir, "a.txt")
    old = Path.join(dir, "old.txt")
    File.write!(file, "old\n")
    File.chmod!(file, 0o755)
    :ok = :file.make_link(String.to_charlist(file), String.to_charlist(old))

    assert {:ok, _} = Menard.write(file, "new\n", format: false)

    assert File.read!(file) == "new\n"
    assert File.read!(old) == "old\n"
    assert (File.stat!(file).mode &&& 0o777) == 0o755
    assert File.ls!(dir) |> Enum.sort() == ["a.txt", "old.txt"]
  end
end
