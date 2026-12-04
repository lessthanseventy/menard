defmodule Menard.Git.Chain do
  @moduledoc """
  Rebases a stack's branches, listed bottom first, onto `onto` one at a time: each in its own
  worktree (a temporary one when it has none) with `git rebase --onto NEW OLD`, where NEW is the
  branch below's new tip and OLD the branch's old base. A conflict stops the chain; the state
  between calls is `menard-chain.json` in the repo's common git dir, so `continue/1` and `abort/1`
  work from any of its worktrees.
  """

  alias Menard.Git
  alias Menard.Git.Conflicts

  @state "menard-chain.json"

  @doc """
  Starts a chain of `branches` (bottom first) onto `onto`. Refused when a chain is in progress or a
  branch's worktree is dirty. Answers `done: true` with each branch's `old` and `new` tip, its
  `commits` and `unchanged`, and `chain_ok`; or `done: false` with the branches done so far and the
  `stopped` one's `worktree` and `conflicts`.
  """
  @spec start(String.t(), [String.t()], String.t()) :: {:ok, map()} | {:error, String.t()}
  def start(dir, branches, onto) do
    with {:ok, file} <- state_file(dir),
         :ok <- idle(file),
         :ok <- listed(branches),
         {:ok, onto_sha} <- sha(dir, onto),
         {:ok, tips} <- tips(dir, branches),
         {:ok, trees} <- worktrees(dir),
         :ok <- clean(branches, trees) do
      steps =
        branches
        |> Enum.zip(tips)
        |> Enum.with_index()
        |> Enum.map(fn {{branch, tip}, i} ->
          %{
            branch: branch,
            old: tip,
            base: old_base(dir, tip, onto_sha, Enum.take(tips, i)),
            worktree: trees[branch],
            temp: false,
            stopped: false,
            new: nil
          }
        end)

      state = %{onto: onto_sha, steps: steps, at: 0}
      save(file, state)
      go(dir, file, state)
    end
  end

  @doc """
  Goes on with the chain stopped on a conflict, from the branch whose rebase has finished.
  Refused while that rebase is still in progress.
  """
  @spec continue(String.t()) :: {:ok, map()} | {:error, String.t()}
  def continue(dir) do
    with {:ok, file} <- state_file(dir),
         {:ok, state} <- load(file),
         {:ok, state} <- finish_stopped(state) do
      go(dir, file, state)
    end
  end

  @doc """
  Ends the chain: the stopped rebase is aborted and every branch put back to its old tip, the
  temporary worktrees and the state file removed.
  """
  @spec abort(String.t()) :: {:ok, map()} | {:error, String.t()}
  def abort(dir) do
    with {:ok, file} <- state_file(dir),
         {:ok, state} <- load(file),
         :ok <- abort_stopped(state),
         :ok <- put_back(dir, state) do
      File.rm!(file)
      {:ok, %{aborted: true, branches: Enum.map(state.steps, &%{branch: &1.branch, tip: &1.old})}}
    end
  end

  @doc "Whether a chain is in progress in the repo of `dir`."
  @spec in_progress?(String.t()) :: boolean()
  def in_progress?(dir) do
    case state_file(dir) do
      {:ok, file} -> File.exists?(file)
      {:error, _} -> false
    end
  end

  defp go(dir, file, %{at: at, steps: steps} = state) when at >= length(steps) do
    File.rm!(file)
    {:ok, %{done: true, chain_ok: chain_ok?(dir, state), branches: replies(dir, state, steps)}}
  end

  defp go(dir, file, %{at: at} = state) do
    step = Enum.at(state.steps, at)
    onto = new_base(state, at)

    if step.base == onto do
      go(dir, file, state |> put_step(%{step | new: step.old}) |> Map.put(:at, at + 1))
    else
      rebase(dir, file, state, step, onto)
    end
  end

  defp rebase(dir, file, state, step, onto) do
    with {:ok, tree, temp} <- tree_for(dir, step) do
      step = %{step | worktree: tree, temp: temp}
      save(file, put_step(state, step))

      case Git.git(tree, ["rebase", "--no-update-refs", "--onto", onto, step.base]) do
        {:ok, _} ->
          done = drop_temp(%{step | new: tip!(tree, step.branch)})
          state = state |> put_step(done) |> Map.put(:at, state.at + 1)
          save(file, state)
          go(dir, file, state)

        {:error, %{out: out}} ->
          stop(dir, file, state, step, out)
      end
    end
  end

  defp stop(dir, file, state, step, out) do
    case Conflicts.read(step.worktree) do
      {:ok, %{op: "rebase"} = conflicts} ->
        state = put_step(state, %{step | stopped: true})
        save(file, state)

        {:ok,
         %{
           done: false,
           branches: replies(dir, state, Enum.take(state.steps, state.at)),
           stopped: %{branch: step.branch, worktree: step.worktree, conflicts: conflicts},
           next: "menard git resolve FILE … in its worktree, then menard git chain --continue (or --abort)"
         }}

      _ ->
        save(file, put_step(state, %{step | stopped: true}))

        {:error,
         "git rebase of #{step.branch} failed with no conflict to resolve: #{String.trim(out)}\n" <>
           "the chain is kept: menard git chain --abort puts every branch back"}
    end
  end

  defp finish_stopped(%{at: at} = state) do
    case Enum.at(state.steps, at) do
      %{stopped: true} = step ->
        case Conflicts.read(step.worktree) do
          {:ok, %{op: "none"}} ->
            moved(state, step, tip!(step.worktree, step.branch))

          {:ok, %{op: op}} ->
            {:error,
             "the #{op} of #{step.branch} in #{step.worktree} is still in progress: " <>
               "menard git resolve its files, then menard git chain --continue"}

          {:error, %{out: out}} ->
            {:error, "git: " <> String.trim(out)}
        end

      _ ->
        {:ok, state}
    end
  end

  defp moved(_state, %{old: old} = step, old) do
    {:error,
     "#{step.branch} did not move: its rebase was aborted or never ran, so the branches above " <>
       "it would rebase onto a tip that never moved; menard git chain --abort puts every branch back"}
  end

  defp moved(state, step, tip) do
    done = drop_temp(%{step | stopped: false, new: tip})
    {:ok, state |> put_step(done) |> Map.put(:at, state.at + 1)}
  end

  defp abort_stopped(%{at: at, steps: steps}) do
    case Enum.at(steps, at) do
      %{worktree: tree, temp: temp} when is_binary(tree) ->
        if File.dir?(tree), do: Git.git(tree, ["rebase", "--abort"])
        if temp, do: remove_tree(tree)
        :ok

      _ ->
        :ok
    end
  end

  # the stopped step too: resolve may have finished its rebase before the abort
  defp put_back(dir, state) do
    state.steps
    |> Enum.take(state.at + 1)
    |> Enum.reject(&(tip!(dir, &1.branch) == &1.old))
    |> Enum.reduce_while(:ok, fn step, :ok ->
      result =
        if is_binary(step.worktree) and not step.temp,
          do: Git.git(step.worktree, ["reset", "-q", "--keep", step.old]),
          else: Git.git(dir, ["update-ref", "refs/heads/" <> step.branch, step.old])

      case result do
        {:ok, _} -> {:cont, :ok}
        {:error, %{out: out}} -> {:halt, {:error, "putting #{step.branch} back: " <> String.trim(out)}}
      end
    end)
  end

  # The latest of merge-base(tip, onto) and the old tips below that is an ancestor of `tip`: a
  # branch based on main keeps only its own commits, and one on the branch below keeps all its own.
  defp old_base(dir, tip, onto, below) do
    {:ok, out} = Git.git(dir, ["merge-base", tip, onto])

    below
    |> Enum.filter(&ancestor?(dir, &1, tip))
    |> Enum.reduce(String.trim(out), fn candidate, best ->
      if ancestor?(dir, best, candidate), do: candidate, else: best
    end)
  end

  defp new_base(state, 0), do: state.onto
  defp new_base(state, at), do: Enum.at(state.steps, at - 1).new

  defp chain_ok?(dir, state) do
    tips = Enum.map(state.steps, & &1.new)
    [state.onto | tips] |> Enum.zip(tips) |> Enum.all?(fn {below, tip} -> ancestor?(dir, below, tip) end)
  end

  defp replies(dir, state, steps) do
    for {step, i} <- Enum.with_index(steps) do
      %{
        branch: step.branch,
        old: step.old,
        new: step.new,
        commits: count(dir, new_base(state, i), step.new),
        unchanged: step.new == step.old
      }
    end
  end

  defp count(dir, base, tip) do
    {:ok, out} = Git.git(dir, ["rev-list", "--count", base <> ".." <> tip])
    String.to_integer(String.trim(out))
  end

  defp ancestor?(dir, a, b), do: match?({:ok, _}, Git.git(dir, ["merge-base", "--is-ancestor", a, b]))

  defp tree_for(_dir, %{worktree: tree}) when is_binary(tree), do: {:ok, tree, false}

  defp tree_for(dir, step) do
    tree = Path.join(System.tmp_dir!(), "menard-chain-#{System.unique_integer([:positive])}")

    case Git.git(dir, ["worktree", "add", "-q", tree, step.branch]) do
      {:ok, _} -> {:ok, tree, true}
      {:error, %{out: out}} -> {:error, "a worktree for #{step.branch}: " <> String.trim(out)}
    end
  end

  defp drop_temp(%{temp: true} = step) do
    remove_tree(step.worktree)
    %{step | worktree: nil, temp: false}
  end

  defp drop_temp(step), do: step

  defp remove_tree(tree), do: Git.git(tree, ["worktree", "remove", "--force", tree])

  defp put_step(state, step),
    do: %{state | steps: Enum.map(state.steps, &if(&1.branch == step.branch, do: step, else: &1))}

  defp tip!(dir, branch) do
    {:ok, out} = Git.git(dir, ["rev-parse", "refs/heads/" <> branch])
    String.trim(out)
  end

  defp sha(dir, rev) do
    case Git.git(dir, ["rev-parse", "--verify", "-q", rev <> "^{commit}"]) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, _} -> {:error, "no commit #{rev}"}
    end
  end

  defp tips(dir, branches) do
    Enum.reduce_while(branches, {:ok, []}, fn branch, {:ok, acc} ->
      case sha(dir, "refs/heads/" <> branch) do
        {:ok, tip} -> {:cont, {:ok, acc ++ [tip]}}
        {:error, _} -> {:halt, {:error, "no branch #{branch}"}}
      end
    end)
  end

  defp listed([]), do: {:error, "name the branches to chain, bottom first"}

  defp listed(branches) do
    case branches -- Enum.uniq(branches) do
      [] -> :ok
      [twice | _] -> {:error, "#{twice} is listed twice"}
    end
  end

  # branch => the path of the worktree it is checked out in
  defp worktrees(dir) do
    case Git.git(dir, ["worktree", "list", "--porcelain"]) do
      {:ok, out} ->
        trees =
          for block <- String.split(out, "\n\n", trim: true),
              lines = String.split(block, "\n"),
              "worktree " <> path <- Enum.take(lines, 1),
              "branch refs/heads/" <> branch <- lines,
              File.dir?(path),
              into: %{},
              do: {branch, path}

        {:ok, trees}

      {:error, %{out: out}} ->
        {:error, "git: " <> String.trim(out)}
    end
  end

  defp clean(branches, trees) do
    Enum.find_value(branches, :ok, fn branch ->
      with tree when is_binary(tree) <- trees[branch],
           {:ok, out} when out != "" <- Git.git(tree, ["status", "--porcelain"]) do
        {:error,
         "#{branch}'s worktree #{tree} is not clean, so nothing moved:\n" <> String.trim_trailing(out)}
      else
        _ -> nil
      end
    end)
  end

  defp state_file(dir) do
    case Git.git(dir, ["rev-parse", "--path-format=absolute", "--git-common-dir"]) do
      {:ok, out} -> {:ok, Path.join(String.trim(out), @state)}
      {:error, %{out: out}} -> {:error, "git: " <> String.trim(out)}
    end
  end

  defp idle(file) do
    if File.exists?(file),
      do: {:error, "a chain is in progress: menard git chain --continue or --abort"},
      else: :ok
  end

  defp save(file, state), do: File.write!(file, JSON.encode!(state))

  defp load(file) do
    case File.read(file) do
      {:ok, text} ->
        %{"onto" => onto, "at" => at, "steps" => steps} = JSON.decode!(text)
        {:ok, %{onto: onto, at: at, steps: Enum.map(steps, &atomized/1)}}

      {:error, :enoent} ->
        {:error, "no chain is in progress"}
    end
  end

  defp atomized(step), do: Map.new(step, fn {key, value} -> {String.to_existing_atom(key), value} end)
end
