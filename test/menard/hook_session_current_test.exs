defmodule Menard.HookSessionCurrentTest do
  use ExUnit.Case, async: true

  alias Menard.Hook.Session

  @tag :tmp_dir
  test "after /clear, the id a harness's hooks last heard is the session's, not the connection's", %{
    tmp_dir: dir
  } do
    env = %{"CLAUDE_CODE_SESSION_ID" => "old-id", "MENARD_HARNESS_PID" => "4242"}
    assert Session.current(env, dir) == "old-id"

    Process.put(:menard_session, env)
    Session.record(%{state: dir, session: "new-id"})

    assert Session.current(env, dir) == "new-id"

    assert Session.current(%{"CLAUDE_CODE_SESSION_ID" => "other", "MENARD_HARNESS_PID" => "7"}, dir) ==
             "other"
  end
end
