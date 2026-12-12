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

    test "the surface is probed in its own `bot.` namespace, node-stamped" do
      # Measured 2026-12-12: the surface serves `bot.surface_discord.health` and
      # (since 0.5.48) `bot.surface_discord.health.<node>`. The `bot_army.` fallback
      # this monitor would otherwise invent has never been a subject a surface served.
      assert BridgeHealthMonitor.probe_subjects(:surface_discord) == %{
               air: "bot.surface_discord.health.air",
               any: "bot.surface_discord.health"
             }
    end

    test "the surface is on the default watch list" do
      assert :surface_discord in BridgeHealthMonitor.default_services()
    end

    test "the node-stamped subject and the any-instance subject differ" do
      for service <- BridgeHealthMonitor.default_services() do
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

  describe "judge_answer/2 — a presence door is heard, a single-seat door is judged" do
    test "surface answering ok:true is serving" do
      assert BridgeHealthMonitor.judge_answer(:surface_discord, %{
               "ok" => true,
               "status" => "ok",
               "node" => "air"
             }) == :serving
    end

    test "surface answering ok:false is degraded, and the reason travels with it" do
      payload = %{
        "ok" => false,
        "status" => "degraded",
        "degraded_by" => "gateway.last_ready_at",
        "node" => "air",
        "version" => "0.5.48"
      }

      assert {:degraded, ^payload} = BridgeHealthMonitor.judge_answer(:surface_discord, payload)
    end

    test "an ok:false from a service that is NOT single-seat still means alive" do
      # The scoping is the point: `request_health/2` never read `ok` before, and
      # changing what bridge/synapse/sre mean is not part of judging the surface.
      for service <- [:bridge, :synapse, :sre_bot] do
        assert BridgeHealthMonitor.judge_answer(service, %{"ok" => false, "status" => "degraded"}) ==
                 :serving,
               "#{service} must stay a presence door"
      end
    end

    test "surface_discord is the only single-seat service" do
      assert BridgeHealthMonitor.single_seat?(:surface_discord)
      refute BridgeHealthMonitor.single_seat?(:bridge)
      refute BridgeHealthMonitor.single_seat?(:synapse)
      refute BridgeHealthMonitor.single_seat?(:sre_bot)
    end

    test "the degraded alert names what was measured" do
      body =
        BridgeHealthMonitor.degraded_alert_payload(:surface_discord, %{
          "ok" => false,
          "status" => "degraded",
          "degraded_by" => "gateway.last_ready_at",
          "node" => "air",
          "version" => "0.5.48"
        })

      assert body["alert"] =~ "gateway.last_ready_at"
      assert body["alert"] =~ "node=\"air\""
      assert body["alert"] =~ "seat is NOT being moved"
      assert body["degraded_by"] == "gateway.last_ready_at"
      assert body["event"] == "context.briefing.alert"
    end
  end

  describe "transport_verdict/4 — the single-seat exception" do
    test "air answering is healthy" do
      assert BridgeHealthMonitor.transport_verdict(
               :surface_discord,
               {:ok, %{"ok" => false}},
               :skipped,
               ~U[2026-12-12 01:00:00Z]
             ) == :air_healthy
    end

    test "a surface that has answered before and is now silent is an outage" do
      # The `any` subject is not a second opinion: the only other instance is a
      # held-down standby. Proof that the subject works comes from history instead.
      assert BridgeHealthMonitor.transport_verdict(
               :surface_discord,
               {:error, :timeout},
               {:error, :timeout},
               ~U[2026-12-12 01:00:00Z]
             ) == :air_down
    end

    test "a surface that has never answered since boot is an unproven subject" do
      assert BridgeHealthMonitor.transport_verdict(
               :surface_discord,
               {:error, :timeout},
               {:error, :timeout},
               nil
             ) == :probe_dead
    end

    test "every other service keeps the two-subject rule" do
      assert BridgeHealthMonitor.transport_verdict(
               :bridge,
               {:error, :timeout},
               {:error, :timeout},
               ~U[2026-12-12 01:00:00Z]
             ) == :probe_dead

      assert BridgeHealthMonitor.transport_verdict(
               :bridge,
               {:error, :timeout},
               {:ok, %{"status" => "ok"}},
               nil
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
