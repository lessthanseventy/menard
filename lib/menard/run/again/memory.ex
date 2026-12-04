defmodule Menard.Run.Again.Memory do
  @moduledoc "The failures `run again` repeats, kept per checkout in menard's log directory."

  @kinds ~w(test zig e2e)

  @doc "What the checkout at `dir` last failed, `%{kind => [entry]}`; `%{}` when nothing."
  @spec read(String.t()) :: %{String.t() => [map()]}
  def read(dir) do
    with {:ok, text} <- File.read(path(dir)), {:ok, %{} = memory} <- JSON.decode(text) do
      Map.take(memory, @kinds)
    else
      _ -> %{}
    end
  end

  @doc "Keeps `memory` for `dir`; one with no entries removes the file."
  @spec write(String.t(), map()) :: :ok
  def write(dir, memory) do
    memory = Map.reject(memory, fn {_kind, entries} -> entries == [] end)

    if memory == %{} do
      File.rm(path(dir))
      :ok
    else
      File.mkdir_p!(Path.dirname(path(dir)))
      File.write!(path(dir), JSON.encode!(memory))
    end
  end

  defp path(dir) do
    hash = :md5 |> :crypto.hash(Path.expand(dir)) |> Base.encode16(case: :lower) |> binary_part(0, 8)
    Path.join([Menard.log_dir(), "again", hash <> ".json"])
  end
end
