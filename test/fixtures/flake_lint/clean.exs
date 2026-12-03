# Process.sleep(10) in a comment is not a call
test "clean" do
  assert_receive :done, 500
  assert Enum.sort(File.ls!(dir)) == ["a"]
end
