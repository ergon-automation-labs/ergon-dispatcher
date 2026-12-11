defmodule BotArmyDispatcher.BridgeHealthMonitorTest do
  use ExUnit.Case, async: true

  alias BotArmyDispatcher.BridgeHealthMonitor

  describe "probe_subjects/1" do
    test "bridge is probed on the subject the bridge actually answers" do
      # Measured 2026-12-11: `bot_army.bridge.health.air` had no responder, so the
      # monitor called a healthy bridge down for weeks and kept the mini standby
      # running beside it. The bridge serves `bot_army.claude.health.<node>`.
      assert BridgeHealthMonitor.probe_subjects(:bridge) == %{
               air: "bot_army.claude.health.air",
               any: "bot_army.claude.health"
             }
    end

    test "sre_bot is probed on `sre`, not on its bot name" do
      assert BridgeHealthMonitor.probe_subjects(:sre_bot) == %{
               air: "bot_army.sre.health.air",
               any: "bot_army.sre.health"
             }
    end

    test "synapse is probed on its own name" do
      assert BridgeHealthMonitor.probe_subjects(:synapse) == %{
               air: "bot_army.synapse.health.air",
               any: "bot_army.synapse.health"
             }
    end

    test "a service nobody named falls back to the convention" do
      assert BridgeHealthMonitor.probe_subjects(:para_bot) == %{
               air: "bot_army.para_bot.health.air",
               any: "bot_army.para_bot.health"
             }
    end

    test "the node-stamped subject and the any-instance subject differ" do
      for service <- [:bridge, :synapse, :sre_bot] do
        %{air: air, any: any} = BridgeHealthMonitor.probe_subjects(service)

        assert String.ends_with?(air, ".air"),
               "#{service}: expected a node-stamped probe, got #{air}"

        refute air == any
      end
    end
  end

  describe "verdict/2" do
    test "air answering is healthy, and the second probe is not asked" do
      assert BridgeHealthMonitor.verdict({:ok, %{"status" => "ok"}}, :skipped) == :air_healthy
    end

    test "air silent but some instance answering is a real outage" do
      assert BridgeHealthMonitor.verdict({:error, :timeout}, {:ok, %{"status" => "ok"}}) ==
               :air_down
    end

    test "nothing answering either subject is a dead probe, not an outage" do
      assert BridgeHealthMonitor.verdict({:error, :timeout}, {:error, :timeout}) == :probe_dead
    end

    test "a decode error on air still counts as air failing, not as a dead probe" do
      assert BridgeHealthMonitor.verdict(
               {:error, "Failed to decode response: :invalid"},
               {:ok, %{"status" => "ok"}}
             ) == :air_down
    end
  end

  describe "failback_action/1" do
    test "air believed primary and measured healthy publishes nothing" do
      assert BridgeHealthMonitor.failback_action(%{
               current_target: :air,
               last_air_success_time: ~U[2026-12-11 05:00:00Z]
             }) == :none
    end

    test "air believed down publishes prefer_air once it answers" do
      assert BridgeHealthMonitor.failback_action(%{
               current_target: :mini,
               last_air_success_time: ~U[2026-12-10 05:00:00Z]
             }) == :prefer_air
    end

    test "the first measurement since boot publishes prefer_air" do
      # The belief resets to :air on restart while the standby keeps running, so
      # "already on air" cannot be inferred from the default. Without this clause
      # a restarted monitor is silent about a standby that is up right now.
      assert BridgeHealthMonitor.failback_action(%{
               current_target: :air,
               last_air_success_time: nil
             }) == :prefer_air
    end
  end
end
