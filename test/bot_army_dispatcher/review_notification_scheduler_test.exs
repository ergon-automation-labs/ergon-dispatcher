defmodule BotArmyDispatcher.ReviewNotificationSchedulerTest do
  use ExUnit.Case
  @moduletag :stores
  @moduletag :integration

  alias BotArmyDispatcher.ReviewNotificationScheduler

  setup do
    case start_supervised(BotArmyDispatcher.Repo) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end

  # Measured 2026-12-15 in air's `dispatcher_bot.log` at 14:29:50 and 15:29:47 — once an hour,
  # forever:
  #
  #   [error] GenServer BotArmyDispatcher.ReviewNotificationScheduler terminating
  #   ** (CaseClauseError) no case clause matching: []
  #
  # `fetch_due_learnings/0` returned `Repo.all/1`'s bare list while the caller matched
  # `{:ok, []}`, `{:ok, learnings}` and `{:error, reason}`. Nothing caught it because this
  # module had no test at all — and a test in this file only runs with `--include stores`.
  test "a tick with nothing due returns a `noreply` instead of raising" do
    state = %{opts: [], last_check: nil, notified_learnings: MapSet.new()}

    assert {:noreply, _state} =
             ReviewNotificationScheduler.handle_info(:check_due_learnings, state)
  end

  test "the lookup keeps the tuple shape its caller branches on" do
    assert {:ok, learnings} = ReviewNotificationScheduler.due_learnings()
    assert is_list(learnings)
  end
end
