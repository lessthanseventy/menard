defmodule Menard.Hook.Project do
  @moduledoc """
  Which mix project a written file belongs to, for the hook's per-project reports.
  """

  # each project's files, the project the nearest mix.exs above the file as the OS follows it
  @doc "The Elixir files among `files`, grouped by their project directory; fetched packages are left out."
  @spec by_project([term()]) :: %{String.t() => [String.t()]}
  def by_project(files) do
    files
    |> Enum.filter(&(is_binary(&1) and elixir?(&1) and File.regular?(&1)))
    |> Enum.map(&{project(real(&1)), &1})
    |> Enum.reject(fn {dir, _file} -> is_nil(dir) or fetched?(dir) end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "The directory of the nearest mix.exs above `file`, or nil."
  @spec project(String.t()) :: String.t() | nil
  def project(file), do: file |> Path.dirname() |> up()

  @doc "Whether `name` is an `.ex` or `.exs` file."
  @spec elixir?(String.t()) :: boolean()
  def elixir?(name), do: Path.extname(name) in [".ex", ".exs"]

  defp up("/"), do: nil
  defp up(dir), do: if(File.regular?(Path.join(dir, "mix.exs")), do: dir, else: up(Path.dirname(dir)))

  # A package as Hex unpacked it, wherever it was put (deps/, a deps-1.2.0/ beside it): someone
  # else's published code, read or patched but never reformatted, and no project to keep a
  # formatter warm for.
  defp fetched?(dir), do: File.regular?(Path.join(dir, "hex_metadata.config"))

  defp real(file) do
    case :file.read_link_all(file) do
      {:ok, target} -> real(Path.expand(to_string(target), Path.dirname(file)))
      {:error, _} -> file
    end
  end
end
