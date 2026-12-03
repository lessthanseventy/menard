defmodule Menard.Run.Zig.RootsTest do
  use ExUnit.Case, async: true

  alias Menard.Run.Zig.Roots

  @build ~S"""
  pub fn build(b: *std.Build) void {
      const mod = b.addModule("native", .{ .root_source_file = b.path("src/root.zig") });
      const exe = b.addExecutable(.{ .name = "x", .root_module = b.createModule(.{ .root_source_file = b.path("src/main.zig") }) });
      const mod_tests = b.addTest(.{ .root_module = mod });
      const run_mod_tests = b.addRunArtifact(mod_tests);
      const exe_tests = b.addTest(.{ .root_module = exe.root_module });
      const run_exe_tests = b.addRunArtifact(exe_tests);
      const mock_mod = b.createModule(.{ .root_source_file = b.path("src/mock.zig") });
      const test_step = b.step("test", "Run tests");
      test_step.dependOn(&run_mod_tests.step);
      test_step.dependOn(&run_exe_tests.step);
      const mock_step = b.step("mock", "Mock");
      mock_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mock_mod })).step);
  }
  """

  test "the roots are those of the tests the test step runs, not of every module" do
    assert {:ok, roots} = Roots.of(@build)
    assert Enum.sort(roots) == ["src/main.zig", "src/root.zig"]
  end

  test "no answer when the step or a test's root cannot be read" do
    assert :error = Roots.of(String.replace(@build, ~s|b.step("test"|, ~s|b.step("check"|))
    assert :error = Roots.of(String.replace(@build, "const mod = ", "const other = "))
  end
end
