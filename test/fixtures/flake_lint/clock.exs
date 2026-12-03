test "clock" do
  assert DateTime.utc_now() == later
  assert System.os_time() > before
end
