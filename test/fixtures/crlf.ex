defmodule Weird.Crlf do
  @moduledoc "CRLF line endings"

  def one, do: 1

  def two(a) do
    a + 2
  end

  @attr "é"
  def three, do: {@attr, "😀", :ok}
end
