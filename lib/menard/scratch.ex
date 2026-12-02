defmodule Menard.Scratch do
  @moduledoc """
  A dry run's scratch copy. A verb that writes several files, each step reading what the one before
  wrote (`clause split` is a chain of moves through the source), runs as it is, on copies: every
  file it reads, at its own absolute path under one temporary directory. The project is not
  written, and the answer names the project's paths.
  """

  @doc """
  `fun` run on a copy of `files` (those that exist) and of what a move looks around in: the
  `mix.exs`, `lib/` and `test/` Elixir files of `root` and of the mix project above each file.
  `fun` is given the scratch directory, where a file's copy is `Path.join(scratch, file)`. Its
  result comes back with every scratch path in it named as the original, and the copy is removed.
  """
  @spec run(String.t(), [String.t()], (String.t() -> Menard.Verbs.result())) :: Menard.Verbs.result()
  def run(root, files, fun) do
    scratch = Path.join(System.tmp_dir!(), "menard-dry-#{System.pid()}-#{System.unique_integer([:positive])}")

    try do
      for file <- copied(root, files) do
        to = Path.join(scratch, file)
        File.mkdir_p!(Path.dirname(to))
        # one gone since the listing is one the verb would not have read either
        File.cp(file, to)
      end

      scratch |> fun.() |> original(scratch)
    after
      File.rm_rf!(scratch)
    end
  end

  defp copied(root, files) do
    projects = Enum.uniq([root | Enum.flat_map(files, &project(Path.dirname(&1)))])

    around =
      for project <- projects,
          file <- [
            Path.join(project, "mix.exs") | Path.wildcard(Path.join(project, "{lib,test}/**/*.{ex,exs}"))
          ],
          do: file

    Enum.filter(Enum.uniq(files ++ around), &File.regular?/1)
  end

  defp project("/"), do: []

  defp project(dir),
    do: if(File.exists?(Path.join(dir, "mix.exs")), do: [dir], else: project(Path.dirname(dir)))

  defp original(%{} = map, scratch), do: Map.new(map, fn {key, value} -> {key, original(value, scratch)} end)
  defp original(list, scratch) when is_list(list), do: Enum.map(list, &original(&1, scratch))

  defp original(tuple, scratch) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> original(scratch) |> List.to_tuple()

  defp original(text, scratch) when is_binary(text), do: String.replace(text, scratch, "")
  defp original(other, _scratch), do: other
end
