defmodule BotArmyDispatcher.BridgeHealthMonitor do
  @moduledoc """
  Monitors multi-service health and manages failover between air (primary) and mini (secondary).

  Supported services:
  - `bridge` (claude_bridge)
  - `synapse` (synapse_bot)
  - `sre_bot` (sre_bot)

  **Behavior per service:**
  - Probes air instance every 5 minutes
  - Tracks consecutive failures (resets on success)
  - On 3 consecutive failures: publishes failover signal to activate mini
  - When air recovers: publishes signal to prefer air
  - After mini is active: retries air every 15 minutes indefinitely

  **NATS Signals:**
  - Probe: the node-stamped health subject in `@probe_subjects` — **not** a name
    invented from the service atom. `bot_army.bridge.health.air` was the guess;
    the bridge answers `bot_army.claude.health.air` (and sre answers
    `bot_army.sre.health.air`, not `bot_army.sre_bot.…`), so two of three probes
    timed out every 5 minutes from 2026-11-28 to 2026-12-11. The monitor read
    "nothing answers this subject" as "air is down" and activated the mini
    standby forever: two bridges answering all ~160 `bridge.*` subjects with
    per-node ETS state, which is how `bridge.job.status` became a coin flip.
  - Probe, second opinion: the node-agnostic `any` subject answers when *some*
    instance is alive. `verdict/2` uses it to tell a real air outage (some
    instance answers, air does not) from a dead probe (nothing answers either).
    A dead probe is never counted as a failure and never fails over; it is
    logged at `:error` with the subject named.
  - Failover: publishes to `system.failover.request` with:
    - `{"service":"{service}","action":"activate_mini"}` - switch to mini
    - `{"service":"{service}","action":"prefer_air"}` - air recovered
  """

  use GenServer
  require Logger

  alias BotArmyLibraryRuntime.NATS.Connection

  @name __MODULE__
  # Health check every 5 minutes
  @health_check_interval_ms 5 * 60 * 1000
  # First check this soon after connecting. A restart used to leave the fleet
  # unmeasured for 5 minutes, and — because `current_target` starts at :air —
  # the monitor could not publish the `prefer_air` that stops a standby that is
  # already running. Ten seconds is enough for the connection to settle.
  @initial_probe_delay_ms 10_000
  # Retry air every 15 minutes when mini is active
  @air_retry_interval_ms 15 * 60 * 1000
  # Failure threshold before failover
  @failure_threshold 3
  # Health check request timeout
  @health_check_timeout_ms 5_000
  # Reconnect delay for NATS issues
  @reconnect_delay_ms 5_000

  # Services to monitor.
  # P10 (2026-09-06, Docker fleet test): this list encodes the operator's
  # multi-node topology (air/mini). In a single-VM Docker fleet nothing
  # answers bot_army.<svc>.health.air and the monitor logs "failed 3 times,
  # activating mini" forever. DISPATCHER_HEALTH_SERVICES overrides the list
  # (comma-separated); unset keeps the legacy default, set-but-empty idles
  # the monitor (starter ships an empty value).
  @monitored_services [:bridge, :synapse, :sre_bot]

  # What each service actually answers, per node. `air` is the node-stamped
  # subject the responder serves only from air (the bridge stamps
  # `bot_army.claude.health.#{bot_node}` from its own config), `any` is answered
  # by whichever instance is alive. The names are the bots', not ours: a
  # monitor that invents a subject measures its own spelling forever.
  @probe_subjects %{
    bridge: %{air: "bot_army.claude.health.air", any: "bot_army.claude.health"},
    synapse: %{air: "bot_army.synapse.health.air", any: "bot_army.synapse.health"},
    sre_bot: %{air: "bot_army.sre.health.air", any: "bot_army.sre.health"}
  }

  defp monitored_services do
    case System.get_env("DISPATCHER_HEALTH_SERVICES") do
      nil ->
        @monitored_services

      "" ->
        []

      csv ->
        csv
        |> String.split(",")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(&String.to_atom/1)
    end
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: @name)
  end

  @impl true
  def init(_opts) do
    # Initialize per-service health tracking
    services =
      Map.new(monitored_services(), fn service ->
        {service,
         %{
           consecutive_failures: 0,
           current_target: :air,
           last_air_success_time: nil,
           last_air_attempt_time: nil
         }}
      end)

    state = %{
      services: services,
      timers: %{},
      conn: nil
    }

    Logger.info(
      "[MultiServiceHealthMonitor] Starting health monitor for #{Enum.count(@monitored_services)} services"
    )

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    case GenServer.call(Connection, :get_connection, 5_000) do
      {:ok, conn} ->
        Connection.subscribe_to_status()
        Logger.info("[MultiServiceHealthMonitor] Connected to NATS")

        # Schedule first health checks for all services
        timers =
          Map.new(monitored_services(), fn service ->
            timer =
              Process.send_after(self(), {:health_check, service}, @initial_probe_delay_ms)

            {service, timer}
          end)

        {:noreply, %{state | conn: conn, timers: timers}}

      {:error, _reason} ->
        Logger.warning("[MultiServiceHealthMonitor] NATS connection not ready, will retry")
        Process.send_after(self(), :connect_retry, @reconnect_delay_ms)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:health_check, service}, state) do
    new_state = perform_health_check(state, service)
    timer = Process.send_after(self(), {:health_check, service}, @health_check_interval_ms)
    {:noreply, %{new_state | timers: Map.put(new_state.timers, service, timer)}}
  end

  @impl true
  def handle_info(:connect_retry, state) do
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info({:nats, :disconnected}, state) do
    Logger.warning("[MultiServiceHealthMonitor] Disconnected from NATS")
    {:noreply, %{state | conn: nil}}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    Logger.info("[MultiServiceHealthMonitor] Reconnected to NATS")
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @doc """
  The subject pair probed for a service: `%{air: ..., any: ...}`.

  A service configured through `DISPATCHER_HEALTH_SERVICES` that has no entry
  falls back to the old convention, `bot_army.<service>.health[.air]`.
  """
  def probe_subjects(service) do
    Map.get(@probe_subjects, service, %{
      air: "bot_army.#{service}.health.air",
      any: "bot_army.#{service}.health"
    })
  end

  @doc """
  What a successful air probe means for the standby.

    * `:prefer_air` — publish failback: air was believed down (`:mini`), or this
      is the first measurement since boot (the belief was unknown, so the
      standby may be up from before the restart).
    * `:none` — air was already believed primary and measured so.
  """
  def failback_action(%{current_target: :mini}), do: :prefer_air
  def failback_action(%{last_air_success_time: nil}), do: :prefer_air
  def failback_action(_), do: :none

  @doc """
  What a probe pair means.

    * `:air_healthy` — air answered.
    * `:air_down` — air did not answer, but some instance did: a real outage.
    * `:probe_dead` — neither answered: the question is broken, not the service.
  """
  def verdict({:ok, _air}, _any), do: :air_healthy
  def verdict({:error, _air}, {:ok, _any}), do: :air_down
  def verdict({:error, _air}, _any), do: :probe_dead

  # Private functions

  defp perform_health_check(state, service) do
    subjects = probe_subjects(service)

    case probe_service(state.conn, service) do
      {:ok, health_response} ->
        on_service_success(state, service, health_response)

      {:error, reason} ->
        Logger.warning(
          "[MultiServiceHealthMonitor] #{service} health check failed on #{subjects.air}: #{inspect(reason)}"
        )

        on_service_failure(state, service)

      {:probe_dead, reason} ->
        on_probe_dead(state, service, subjects, reason)
    end
  end

  defp probe_service(conn, _service) when is_nil(conn), do: {:probe_dead, :nats_unavailable}

  defp probe_service(conn, service) do
    subjects = probe_subjects(service)
    air_result = request_health(conn, subjects.air)

    # Only ask the second question when the first one failed: on a healthy fleet
    # this is one request per service, as before.
    any_result =
      case air_result do
        {:ok, _} -> :skipped
        {:error, _} -> request_health(conn, subjects.any)
      end

    case verdict(air_result, any_result) do
      :air_healthy -> {:ok, elem(air_result, 1)}
      :air_down -> {:error, elem(air_result, 1)}
      :probe_dead -> {:probe_dead, elem(air_result, 1)}
    end
  end

  defp request_health(conn, subject) do
    try do
      case Gnat.request(conn, subject, "{}", timeout: @health_check_timeout_ms) do
        {:ok, response} ->
          case Jason.decode(response.body) do
            {:ok, decoded} ->
              Logger.debug("[MultiServiceHealthMonitor] #{subject} health: #{decoded["status"]}")
              {:ok, decoded}

            {:error, reason} ->
              {:error, "Failed to decode response: #{inspect(reason)}"}
          end

        {:error, reason} ->
          {:error, reason}
      end
    rescue
      e -> {:error, "Health check exception: #{inspect(e)}"}
    end
  end

  # A probe whose subject nobody answers says nothing about the service. Counting
  # it as a failure is how a standby ends up running beside a healthy primary:
  # from 2026-11-28 to 2026-12-11 `bot_army.bridge.health.air` was never a subject
  # any bot served, so the monitor activated the mini bridge every third probe and
  # both bridges answered all ~160 `bridge.*` subjects with per-node state.
  defp on_probe_dead(state, service, subjects, reason) do
    Logger.error(
      "[MultiServiceHealthMonitor] #{service} probe is dead, not a verdict: nothing answered " <>
        "#{subjects.air} or #{subjects.any} (#{inspect(reason)}). Not counting this as an air " <>
        "failure and not failing over — fix the subject, not the service."
    )

    service_state = state.services[service]

    updated_service = %{
      service_state
      | consecutive_failures: 0,
        last_air_attempt_time: DateTime.utc_now()
    }

    %{state | services: Map.put(state.services, service, updated_service)}
  end

  defp on_service_success(state, service, _health_response) do
    service_state = state.services[service]
    subject = probe_subjects(service).air

    case failback_action(service_state) do
      :prefer_air ->
        Logger.info(
          "[MultiServiceHealthMonitor] #{service} air is healthy (#{subject} answered), " <>
            "publishing prefer_air so no standby keeps answering beside it"
        )

        publish_failover_signal(service, "prefer_air")

      :none ->
        Logger.debug("[MultiServiceHealthMonitor] #{service} air healthy (primary active)")
    end

    updated_service = %{
      service_state
      | consecutive_failures: 0,
        last_air_success_time: DateTime.utc_now()
    }

    %{state | services: Map.put(state.services, service, updated_service)}
  end

  defp on_service_failure(state, service) do
    service_state = state.services[service]
    new_failures = service_state.consecutive_failures + 1

    cond do
      new_failures < @failure_threshold ->
        Logger.warning(
          "[MultiServiceHealthMonitor] #{service} air health check #{new_failures}/#{@failure_threshold} failed"
        )

        updated_service = %{
          service_state
          | consecutive_failures: new_failures,
            last_air_attempt_time: DateTime.utc_now()
        }

        %{state | services: Map.put(state.services, service, updated_service)}

      new_failures == @failure_threshold ->
        Logger.error(
          "[MultiServiceHealthMonitor] #{service} air failed #{@failure_threshold} times, activating mini"
        )

        publish_failover_signal(service, "activate_mini")

        updated_service = %{
          service_state
          | consecutive_failures: new_failures,
            current_target: :mini,
            last_air_attempt_time: DateTime.utc_now()
        }

        %{state | services: Map.put(state.services, service, updated_service)}

      true ->
        # Already on mini, continue retrying air
        Logger.warning(
          "[MultiServiceHealthMonitor] #{service} air still unavailable, will retry in 15 min"
        )

        updated_service = %{
          service_state
          | consecutive_failures: new_failures,
            last_air_attempt_time: DateTime.utc_now()
        }

        %{state | services: Map.put(state.services, service, updated_service)}
    end
  end

  defp publish_failover_signal(service, action) do
    try do
      case GenServer.call(Connection, :get_connection, 5_000) do
        {:ok, conn} ->
          payload = Jason.encode!(%{"service" => Atom.to_string(service), "action" => action})
          Gnat.pub(conn, "system.failover.request", payload)

          Logger.info(
            "[MultiServiceHealthMonitor] Published #{service} failover signal: #{action}"
          )

        {:error, reason} ->
          Logger.error(
            "[MultiServiceHealthMonitor] Failed to publish #{service} failover signal: #{inspect(reason)}"
          )
      end
    rescue
      e ->
        Logger.error(
          "[MultiServiceHealthMonitor] Exception publishing #{service} failover: #{inspect(e)}"
        )
    end
  end
end
