test "waived" do
  # flake-ok: the sleep is the thing under test
  Process.sleep(10)
  Process.sleep(10) # flake-ok: a throttle's own interval
  Process.sleep(10) # flake-ok
end
