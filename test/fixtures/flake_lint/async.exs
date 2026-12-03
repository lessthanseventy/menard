use ExUnit.Case, async: true

test "global" do
  Application.put_env(:a, :b, 1)
  start_supervised({Srv, name: Srv})
end
