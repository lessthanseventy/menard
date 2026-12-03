use ExUnit.Case, async: false

test "global" do
  Application.put_env(:a, :b, 1)
end
