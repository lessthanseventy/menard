test "port" do
  start(port: 4040)
  :gen_tcp.listen(0, [])
end
