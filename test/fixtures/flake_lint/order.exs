test "order" do
  assert File.ls!(dir) == ["a", "b"]
  assert Enum.sort(Map.keys(m)) == [:a]
end
