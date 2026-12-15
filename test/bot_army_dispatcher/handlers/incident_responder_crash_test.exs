defmodule BotArmyDispatcher.Handlers.IncidentResponderCrashTest do
  @moduledoc """
  A door that raises is a door that answers nothing.

  Measured 2026-12-15 on `mini`, dispatcher 0.5.104: every `bridge.incident.list` request
  killed the responder with `Protocol.UndefinedError` (an Ecto struct handed to
  `Jason.encode!`), and the supervisor restarted it two milliseconds later. From the wire the
  door looked subscribed and silent — the census had recorded it silent on three budgets
  (12 s, 24 s, 36 s) while `bridge.incident.get` answered a refusal in 0.12 s from the same
  process. The encoder bug is fixed; this test is about the shape of the failure: the handler
  must turn its own crash into the fleet's error reply, because a caller cannot tell a crash
  loop from a slow door.

  The responder is a singleton that also owns three NATS subscriptions, so a per-request
  restart is not a free retry: it drops the subscription for real if the restart ever loses
  the connection.
  """
  use ExUnit.Case, async: true

  alias BotArmyDispatcher.Handlers.IncidentResponder

  describe "a door that dies while building its answer" do
    # `Repo.get/2` raises `Ecto.Query.CastError` for an id that is not a UUID, which is the
    # cheapest honest way to make the real dispatch path raise. Before the rescue, this killed
    # the caller's process and the door answered nothing.
    test "answers the fleet's error body instead of taking the responder down" do
      msg = %{
        topic: "bridge.incident.get",
        reply_to: nil,
        headers: [],
        body: ~s({"id": "not-a-uuid"})
      }

      assert :ok = IncidentResponder.answer(msg)
    end

    test "the error body says the fault is in the door, and names it" do
      body = "bridge.incident.list" |> IncidentResponder.crash_answer() |> Jason.decode!()

      assert body["ok"] == false
      assert body["code"] == "internal_error"
      assert body["error"] =~ "bridge.incident.list"

      assert body["error"] =~
               "the fault is in this responder, not in the request"
    end

    test "a subject this responder does not own is still ignored quietly" do
      assert :ok = IncidentResponder.answer(%{topic: "some.other.subject", reply_to: nil})
    end
  end
end
