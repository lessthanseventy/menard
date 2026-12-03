defmodule Menard.ZigOutline do
  @moduledoc """
  A Zig file's top-level declarations as data: each `fn`, `test`, `const` (a struct, enum, union or
  opaque is named as one) and `var`, with the lines it spans, its `///` doc comment included.

  It reads the layout `zig fmt` gives, where a top-level declaration starts at column 0 and runs to
  the next one; it does not parse Zig. Members inside a struct are not listed: the struct's span
  holds them.
  """

  @start ~r/^(?:pub\s+)?(?:(?:export|inline|noinline|threadlocal|extern(?:\s+"[^"]*")?)\s+)*(fn|const|var|test)\b/
  @boundary ~r/^(?:comptime\s*\{|usingnamespace\b)/

  @doc "The declarations of `source`, in file order: `%{kind, name, pub, lines: [first, last]}`."
  @spec run(String.t()) :: [map()]
  def run(source) when is_binary(source) do
    lines = source |> String.split("\n") |> Enum.with_index(1)

    starts =
      for {text, n} <- lines, kind = kind(text), do: {n, kind, text}

    bounds = Enum.map(starts, &elem(&1, 0))
    by_line = Map.new(lines, fn {text, n} -> {n, text} end)

    starts
    |> Enum.zip(Enum.drop(bounds, 1) ++ [map_size(by_line) + 1])
    |> Enum.flat_map(fn {{n, kind, text}, next} ->
      if kind == :skip,
        do: [],
        else: [
          %{
            kind: kind(kind, text),
            name: name(kind, text),
            pub: String.starts_with?(text, "pub "),
            lines: [first(by_line, n), last(by_line, n, next)]
          }
        ]
    end)
  end

  @doc """
  The declaration `query` names: a function, const or var by its name, a test as `test "its name"`
  (a bare name falls back to a test when no other declaration has it). `{:error, why}` lists what
  there is when none or several fit.
  """
  @spec get(String.t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def get(source, query) do
    decls = run(source)
    {tests?, name} = query(query)

    pool =
      if tests?, do: Enum.filter(decls, &(&1.kind == :test)), else: Enum.reject(decls, &(&1.kind == :test))

    hit = &Enum.filter(&1, fn d -> d.name == name end)

    case {hit.(pool), if(tests?, do: [], else: hit.(Enum.filter(decls, &(&1.kind == :test))))} do
      {[d], _} ->
        {:ok, slice(source, d)}

      {[], [d]} ->
        {:ok, slice(source, d)}

      {[], []} ->
        {:error,
         "no declaration #{inspect(name)}: #{decls |> Enum.take(40) |> Enum.map_join(", ", &label/1)}"}

      {many, _} ->
        {:error,
         "#{inspect(name)} is #{length(many)} declarations, at #{Enum.map_join(many, ", ", &"L#{hd(&1.lines)}")}"}
    end
  end

  @doc "The declaration whose lines hold `line`, as `get` answers it."
  @spec at(String.t(), pos_integer()) :: {:ok, map()} | {:error, String.t()}
  def at(source, line) do
    case Enum.find(run(source), fn %{lines: [a, b]} -> line in a..b end) do
      nil -> {:error, "no top-level declaration holds line #{line}"}
      d -> {:ok, slice(source, d)}
    end
  end

  @doc "A declaration as its label: `pub fn draw`, `test \"draws\"`."
  @spec label(map()) :: String.t()
  def label(%{kind: :test, name: name}), do: "test #{inspect(name)}"
  def label(%{kind: kind, name: name, pub: pub}), do: "#{if pub, do: "pub ", else: ""}#{kind} #{name}"

  defp slice(source, %{name: name, lines: [a, b]} = d) do
    code = source |> String.split("\n") |> Enum.slice((a - 1)..(b - 1)) |> Enum.join("\n")
    %{code: code, lines: [a, b], name_arity: name, label: label(d)}
  end

  defp query("test " <> rest), do: {true, rest |> String.trim() |> String.trim("\"")}
  defp query(name), do: {false, name}

  defp kind(text) do
    cond do
      Regex.match?(@boundary, text) -> :skip
      m = Regex.run(@start, text) -> m |> Enum.at(1) |> String.to_atom()
      true -> nil
    end
  end

  # a const holding a type is named for it
  defp kind(:const, text) do
    case Regex.run(~r/=\s*(?:packed\s+|extern\s+)?(struct|enum|union|opaque)\b/, text) do
      [_, type] -> String.to_atom(type)
      nil -> :const
    end
  end

  defp kind(kind, _text), do: kind

  defp name(:test, text) do
    case Regex.run(~r/^test\s+(?:"((?:[^"\\]|\\.)*)"|(\w+))/, text) do
      [_, str] -> str
      [_, "", id] -> id
      _ -> ""
    end
  end

  defp name(_kind, text) do
    case Regex.run(~r/\b(?:fn|const|var)\s+(?:@"([^"]+)"|(\w+))/, text) do
      [_, "", id] -> id
      [_, quoted] -> quoted
      _ -> ""
    end
  end

  # the `///` lines directly above
  defp first(by_line, n) do
    if n > 1 and String.starts_with?(by_line[n - 1], "///"), do: first(by_line, n - 1), else: n
  end

  # up to the next declaration, less the blank, `//` and `///` lines before it
  defp last(by_line, n, next) do
    Enum.find((next - 1)..n//-1, n, fn l ->
      text = by_line[l]
      String.trim(text) != "" and not String.starts_with?(text, "//")
    end)
  end
end
