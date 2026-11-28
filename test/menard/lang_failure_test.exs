defmodule Menard.LangFailureTest do
  # A tool that fails for a reason that is no fault of the file is not a refusal, and a linter that
  # crashed is not a clean file. Each tool real, as in LangTest.
  use ExUnit.Case, async: true

  alias Menard.Lang

  @moduletag :tmp_dir

  defp file(dir, name), do: Path.join(dir, name)

  if System.find_executable("gofmt") do
    test "gofmt: a syntax error refuses", %{tmp_dir: dir} do
      assert {:error, "not parseable: " <> _} = Lang.parse(file(dir, "a.go"), "package a\nfunc {")
      assert :ok = Lang.parse(file(dir, "a.go"), "package a\n")
    end
  end

  if System.find_executable("yamlfmt") do
    test "yamlfmt: a syntax error refuses", %{tmp_dir: dir} do
      assert {:error, "not parseable: " <> _} = Lang.parse(file(dir, "a.yaml"), "a: [1\n")
      assert :ok = Lang.parse(file(dir, "a.yaml"), "a: 1\n")
    end
  end

  if System.find_executable("rustfmt") do
    test "rustfmt: a syntax error refuses, a config it cannot read does not", %{tmp_dir: dir} do
      assert {:error, "not parseable: " <> _} = Lang.parse(file(dir, "a.rs"), "fn {")
      assert :ok = Lang.parse(file(dir, "a.rs"), "fn a() {}\n")

      File.write!(file(dir, "rustfmt.toml"), ~s(max_width = "x"\n))
      assert :ok = Lang.parse(file(dir, "a.rs"), "fn a() {}\n")
    end
  end

  if System.find_executable("stylua") != nil and System.find_executable("luac") != nil do
    test "stylua: a config it cannot read leaves the code as it was", %{tmp_dir: dir} do
      File.write!(file(dir, "stylua.toml"), ~s(indent_type = "Bogus"\n))
      assert :ok = Lang.parse(file(dir, "a.lua"), "x = 1\n")
    end
  end

  if System.find_executable("ruff") do
    test "a linter that crashed says so, not that the file is clean", %{tmp_dir: dir} do
      File.write!(file(dir, "ruff.toml"), "bogus = [\n")
      File.write!(file(dir, "a.py"), "import os\n")

      assert [%{kind: "ruff", message: message, at: at}] = Lang.lint(file(dir, "a.py"))
      assert message =~ "ruff"
      assert at == file(dir, "a.py")
    end
  end
end
