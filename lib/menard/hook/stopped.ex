defmodule Menard.Hook.Stopped do
  @moduledoc """
  The note for a `git rebase`, `merge`, `cherry-pick`, `pull` or `am` that stopped on conflicts: it
  names the verbs that read and resolve them. Never a refusal.
  """

  alias Menard.Hook.Fetched

  @note "conflicts: menard git conflicts lists each hunk with its function; " <>
          "menard git resolve FILE N=ours|theirs|both resolves and continues"

  @doc "`answer` with the note added when the Bash call `hook` ran a git verb that stopped on conflicts."
  @spec add(Menard.Hook.answer(), map()) :: Menard.Hook.answer()
  def add(answer, hook) do
    if joins?(hook.input["command"] || "") and conflicted?(output(hook)) do
      case answer do
        :quiet -> {:context, @note}
        {kind, text} -> {kind, text <> "\n" <> @note}
      end
    else
      answer
    end
  end

  defp joins?(command) do
    command
    |> Fetched.stages()
    |> Enum.any?(
      &(&1 =~
          ~r/^git(?:\s+(?:-[Cc]\s+(?:"[^"]*"|'[^']*'|\S+)|--\S+))*\s+(?:rebase|merge|cherry-pick|pull|am)(?=\s|$)/)
    )
  end

  defp conflicted?(text), do: text =~ "CONFLICT (" or text =~ "could not apply"

  defp output(hook) do
    [hook.response["stdout"], hook.response["stderr"], hook.error, hook.reply]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n")
  end
end
