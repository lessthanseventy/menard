defmodule Menard.Verbs.Version do
  @moduledoc "The `version` verb (`Menard.Verbs`): which menard, on which Elixir and OTP. The first question of any install: menard runs on its own pinned toolchain, not the caller's."

  alias Menard.MCP.Reply

  # the optional anubis_mcp's, as Menard.MCP is
  @compile {:no_warn_undefined, Reply}

  @spec run(Menard.Verbs.params()) :: Menard.Verbs.result()
  def run(_params) do
    {:ok, %{menard: loaded(), elixir: System.version(), otp: System.otp_release(), newer: newer()}}
  end

  @doc """
  The reply as one line: `menard 0.5.0 on Elixir 1.19.4 / OTP 27`, and `, behind the installed
  0.6.0` while a newer install is there for it to take up.
  """
  @spec line(map()) :: String.t()
  def line(%{menard: menard, elixir: elixir, otp: otp, newer: nil}),
    do: "menard #{menard} on Elixir #{elixir} / OTP #{otp}"

  def line(%{newer: newer} = reply), do: line(%{reply | newer: nil}) <> ", behind the installed #{newer}"

  # The build on the code path, not the application's spec: a server that took a new install up
  # keeps the spec it started with. Under `bin/menard --frozen` nothing has loaded the app.
  defp loaded do
    with path when is_list(path) <- :code.where_is_file(~c"menard.app"),
         {:ok, [{:application, :menard, props}]} <- :file.consult(path) do
      to_string(props[:vsn])
    else
      _ -> to_string(Application.spec(:menard, :vsn) || Mix.Project.config()[:version])
    end
  end

  defp newer do
    if Code.ensure_loaded?(Reply) do
      case Reply.superseded() do
        nil -> nil
        dir -> Path.basename(dir)
      end
    end
  end
end
