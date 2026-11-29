defmodule Menard.Run.FormatterConfig do
  @moduledoc """
  What a project's `.formatter.exs` says `mix format` takes, evaluated in this VM or, where the file
  asks the file system, in one of its own.
  """

  @doc """
  What `mix format` takes in `dir`: the inputs, and each `subdirectories:` match's own
  .formatter.exs inputs (Phoenix's priv/*/migrations), relative to it.
  """
  @spec formatter_inputs(String.t()) :: [String.t()]
  def formatter_inputs(dir) do
    case read_formatter_inputs(dir) do
      {:ok, inputs} -> inputs
      {:error, _why} -> []
    end
  end

  @doc """
  Whether `file`, an absolute path, is among what `mix format` takes in `dir`, or `{:error, why}`
  with the error a `.formatter.exs` that does not evaluate raised. One evaluated in a VM of its
  own is asked once for each file, and what it gave kept until it is written again: a file made
  since is in nothing kept, so it is asked again the first time it is asked of.
  """
  @spec formatter_takes(String.t(), String.t()) :: {:ok, boolean()} | {:error, String.t()}
  def formatter_takes(dir, file) do
    with {:ok, inputs} <- read_inputs(dir, file),
         do: {:ok, file in Enum.map(inputs, &Path.expand/1)}
  end

  @doc """
  What `mix format` takes in `dir`, or `{:error, why}` with the error of the `.formatter.exs`,
  its own or a subdirectory's, that does not evaluate.
  """
  @spec read_formatter_inputs(String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def read_formatter_inputs(dir), do: read_inputs(dir, nil)

  # the project's .formatter.exs, or why it could not be read: it is code, and may raise. `file` is
  # the one it is read for, nil when it is read for all it takes.
  defp formatter_opts(dir, file) do
    dot = Path.join(dir, ".formatter.exs")

    try do
      case File.read(dot) do
        {:ok, source} -> evaluated(dot, dir, source =~ ~r/\b(Path|File|System)\./, file)
        {:error, _} -> {:ok, []}
      end
    rescue
      e -> {:error, Exception.message(e)}
    end
  end

  # A .formatter.exs that asks the file system (`Path.wildcard("lib/*.ex")`) means its own
  # directory, and this VM's is menard's, or the session's first: evaluated in a VM of its own,
  # there. One that is a literal, as nearly all are, costs no VM.
  defp evaluated(dot, _dir, false, _file), do: {:ok, elem(Code.eval_file(dot), 0)}

  # What a VM gave is kept with the files it was read for. It holds for a file among its inputs,
  # and for one it was read for, in or out: any other may have been made since, and is in nothing
  # kept.
  defp evaluated(dot, dir, true, file) do
    key = {__MODULE__, :formatter, dot}
    stamp = stamp(dot)

    {opts, asked} =
      case :persistent_term.get(key, nil) do
        {^stamp, opts, asked} -> {opts, asked}
        _other -> {nil, []}
      end

    if opts != nil and file != nil and (file in asked or file in Enum.map(own(dir, opts), &Path.expand/1)) do
      {:ok, opts}
    else
      # one gone by now is not in what the VM gives, and made again it would be: asked again then
      asked = Enum.filter(Enum.uniq(List.wrap(file) ++ asked), &File.regular?/1)
      dot |> in_own_vm(dir) |> keep(key, stamp, asked)
    end
  end

  defp keep({:ok, opts} = ok, key, stamp, asked) when stamp != nil do
    :persistent_term.put(key, {stamp, opts, asked})
    ok
  end

  defp keep(answer, _key, _stamp, _asked), do: answer

  # nil while the file is too new for its mtime, in whole seconds, to tell it from its next writing
  defp stamp(dot) do
    %{mtime: mtime, size: size} = File.stat!(dot, time: :posix)
    if mtime < System.os_time(:second) - 1, do: {mtime, size}
  end

  defp in_own_vm(dot, dir) do
    code = "IO.write(Base.encode64(:erlang.term_to_binary(elem(Code.eval_file(hd(System.argv())), 0))))"

    case Menard.host_cmd(dir, ["elixir", "-e", code, dot], label: "elixir .formatter.exs", timeout: 30_000) do
      {out, 0} ->
        # not `:safe`: a plugin's module is an atom this VM has not met, and the file is the
        # project's own, evaluated here when it is a literal
        {:ok, out |> String.split("\n") |> List.last() |> Base.decode64!() |> :erlang.binary_to_term()}

      {out, _status} ->
        {:error, out |> String.trim() |> String.split("\n") |> hd()}
    end
  end

  defp read_inputs(dir, file) do
    with {:ok, opts} <- formatter_opts(dir, file), do: inputs(dir, opts, file)
  end

  defp inputs(dir, opts, file) do
    subdirs = for sub <- List.wrap(opts[:subdirectories]), path <- glob(dir, sub), File.dir?(path), do: path

    with {:ok, inputs} <-
           Enum.reduce_while(subdirs, {:ok, own(dir, opts)}, &with_subdirectory(dir, file, &1, &2)),
         do: {:ok, Enum.uniq(inputs)}
  end

  defp own(dir, opts), do: Enum.flat_map(List.wrap(opts[:inputs]), &glob(dir, &1))

  # the glob under dir, not dir joined into it: a dir with glob characters in its name (`p[x]`)
  # matched nothing
  defp glob(dir, pattern) do
    for path <- :filelib.wildcard(to_charlist(pattern), to_charlist(dir)),
        do: Path.join(dir, to_string(path))
  end

  defp with_subdirectory(dir, file, sub, {:ok, inputs}) do
    case read_inputs(sub, file) do
      {:ok, more} -> {:cont, {:ok, inputs ++ more}}
      {:error, why} -> {:halt, {:error, "#{Path.relative_to(sub, dir)}/.formatter.exs: #{why}"}}
    end
  end
end
