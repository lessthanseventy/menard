defmodule Menard.Run.Zig.Roots do
  @moduledoc """
  The root source files of the tests `zig build test` runs, read from build.zig's text.

  Only what hangs under the step named "test" counts: a module whose tests run under another step
  (a mock, a bench) is no root of it. Where the text does not say which file a test's module is
  rooted at, there is no answer, and the caller refuses.
  """

  @doc """
  The root files (as written in `b.path("…")`) of every `addTest` the `test` step depends on, or
  `:error` when build.zig has no `test` step, or a test's root cannot be told from the text.
  """
  @spec of(String.t()) :: {:ok, [String.t()]} | :error
  def of(build) do
    consts = consts(build)

    with [_, step] <- Regex.run(~r/const (\w+) = b\.step\("test"/, build),
         [_ | _] = deps <- calls(build, "#{step}.dependOn("),
         [_ | _] = tests <- deps |> closure(consts) |> Enum.flat_map(&calls(&1, "addTest(")) |> Enum.uniq(),
         roots when is_list(roots) <- tests |> Enum.map(&root(&1, consts)) |> all() do
      {:ok, Enum.uniq(roots)}
    else
      _ -> :error
    end
  end

  # `const NAME = RHS;`, RHS to the `;` outside any bracket
  defp consts(build) do
    ~r/const (\w+) = /
    |> Regex.scan(build, return: :index)
    |> Map.new(fn [{start, len}, {name_at, name_len}] ->
      rest = binary_part(build, start + len, byte_size(build) - start - len)
      {binary_part(build, name_at, name_len), until_semicolon(rest, 0, "")}
    end)
  end

  defp until_semicolon("", _depth, acc), do: acc
  defp until_semicolon(<<";", _::binary>>, 0, acc), do: acc

  defp until_semicolon(<<c, rest::binary>>, depth, acc) when c in ~c"({[",
    do: until_semicolon(rest, depth + 1, <<acc::binary, c>>)

  defp until_semicolon(<<c, rest::binary>>, depth, acc) when c in ~c")}]",
    do: until_semicolon(rest, depth - 1, <<acc::binary, c>>)

  defp until_semicolon(<<c, rest::binary>>, depth, acc), do: until_semicolon(rest, depth, <<acc::binary, c>>)

  # the text between the parentheses of each `PREFIX…)` in `text`
  defp calls(text, prefix) do
    text
    |> :binary.matches(prefix)
    |> Enum.map(fn {at, len} ->
      rest = binary_part(text, at + len, byte_size(text) - at - len)
      balanced(rest, 1, "")
    end)
  end

  defp balanced("", _depth, acc), do: acc
  defp balanced(<<")", _::binary>>, 1, acc), do: acc
  defp balanced(<<")", rest::binary>>, depth, acc), do: balanced(rest, depth - 1, acc <> ")")
  defp balanced(<<"(", rest::binary>>, depth, acc), do: balanced(rest, depth + 1, acc <> "(")
  defp balanced(<<c, rest::binary>>, depth, acc), do: balanced(rest, depth, <<acc::binary, c>>)

  # the texts, the declarations of the names they mention, and theirs in turn
  defp closure(texts, consts), do: closure(texts, consts, MapSet.new(), [])

  defp closure([], _consts, _seen, acc), do: acc

  defp closure([text | rest], consts, seen, acc) do
    names =
      ~r/\b[A-Za-z_]\w*\b/
      |> Regex.scan(text)
      |> List.flatten()
      |> Enum.filter(&(Map.has_key?(consts, &1) and not MapSet.member?(seen, &1)))
      |> Enum.uniq()

    closure(Enum.map(names, &Map.fetch!(consts, &1)) ++ rest, consts, Enum.into(names, seen), [text | acc])
  end

  # an inline `root_source_file`, or the one in the declaration `.root_module = NAME…` names; two
  # literals in one declaration (a module with another created inside it) cannot be told apart
  defp root(test, consts) do
    text =
      case Regex.run(~r/\.root_module\s*=\s*(\w+)/, test) do
        [_, name] -> Map.get(consts, name, "")
        nil -> test
      end

    case Regex.scan(~r/root_source_file\s*=\s*b\.path\("([^"]+\.zig)"\)/, text, capture: :all_but_first) do
      [[path]] -> path
      _ -> :error
    end
  end

  defp all(roots), do: if(:error in roots, do: :error, else: roots)
end
