defmodule BotArmyDispatcher.Handlers.LearningReviewResponderTest do
  @moduledoc """
  `bridge.learning.get` was silent for every caller that asked without a
  `learning_id`: `{:ok, %{}}` matched neither the `%{"learning_id" => _}` clause
  nor the `{:error, _}` fallback, so a `CaseClauseError` killed the responder
  mid-request. 138 of those in one day's dispatcher log.
  """
  use ExUnit.Case, async: true

  alias BotArmyDispatcher.Handlers.LearningReviewResponder

  defp msg(topic), do: %{topic: topic, body: "{}", reply_to: nil}

  describe "the guard" do
    test "a raising handler does not take the responder with it" do
      fun = fn _msg, _state -> raise "handler bug" end

      assert LearningReviewResponder.guarded(msg("bridge.learning.get"), %{}, fun) == :ok
    end

    test "an exit is caught too" do
      fun = fn _msg, _state -> exit(:database_gone) end

      assert LearningReviewResponder.guarded(msg("bridge.learning.get"), %{}, fun) == :ok
    end

    test "a normal return passes through untouched" do
      assert LearningReviewResponder.guarded(msg("bridge.learning.get"), %{}, fn _, _ ->
               :handled
             end) == :handled
    end
  end
end
