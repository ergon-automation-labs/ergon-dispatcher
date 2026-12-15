defmodule BotArmyDispatcher.Handlers.IncidentResponder do
  @moduledoc """
  Bridge API responder for incident queries.

  Subscribes to:
  - `bridge.incident.list` — list incidents with filtering and pagination
  - `bridge.incident.get` — retrieve a single incident by ID

  Responds with standard bridge reply format:
  ```json
  {
    "ok": true,
    "data": { "incidents": [...], "total_count": N, "limit": 50, "offset": 0 },
    "schema_version": "1.0",
    "timestamp": "..."
  }
  ```
  """

  use GenServer
  require Logger

  alias BotArmyDispatcher.IncidentStore
  alias BotArmyDispatcher.Schemas.Incident
  alias BotArmyLibraryRuntime.NATS.{Reply, Requirements}

  @reconnect_delay_ms 5000
  @version Mix.Project.config()[:version]

  @subjects [
    %{subject: "bridge.incident.list", type: :request_reply, description: "List incidents"},
    %{subject: "bridge.incident.get", type: :request_reply, description: "Get incident by ID"},
    %{
      subject: "dispatcher.retry.confidence",
      type: :request_reply,
      description: "Query oracle confidence for a bot"
    }
  ]

  # What each of these doors cannot answer without. The row is what both the refusal and the
  # advertised `required:` come from, so the two cannot disagree.
  @requires %{
    "bridge.incident.list" => [],
    "bridge.incident.get" => ["id"],
    "dispatcher.retry.confidence" => ["bot_name"]
  }

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    Logger.info("[IncidentResponder] Starting incident responder")
    state = %{subscriptions: [], conn: nil, opts: opts}
    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    case GenServer.call(BotArmyLibraryRuntime.NATS.Connection, :get_connection, 5000) do
      {:ok, conn} ->
        BotArmyLibraryRuntime.NATS.Connection.subscribe_to_status()
        Logger.info("[IncidentResponder] Connected to NATS, subscribing to incident topics")

        subscriptions = setup_subscriptions(conn)
        BotArmyLibraryRuntime.Registry.register("incident_responder", subjects(), @version)

        {:noreply, %{state | subscriptions: subscriptions, conn: conn}}

      {:error, _reason} ->
        Logger.warning("[IncidentResponder] NATS connection not ready, will retry")
        Process.send_after(self(), :connect_retry, @reconnect_delay_ms)
        {:noreply, state}
    end
  end

  @doc "The doors this responder answers, each with the fields it cannot answer without."
  def subjects do
    Enum.map(@subjects, &Map.put(&1, :required, Requirements.required(@requires, &1.subject)))
  end

  defp setup_subscriptions(conn) do
    subjects = ["bridge.incident.list", "bridge.incident.get", "dispatcher.retry.confidence"]

    subjects
    |> Enum.map(fn subject ->
      case Gnat.sub(conn, self(), subject) do
        {:ok, sub} ->
          Logger.info("[IncidentResponder] Subscribed to #{subject}")
          sub

        {:error, reason} ->
          Logger.error(
            "[IncidentResponder] Failed to subscribe to #{subject}: #{inspect(reason)}"
          )

          nil
      end
    end)
    |> Enum.filter(&(not is_nil(&1)))
  end

  @impl true
  def handle_info(:connect_retry, state) do
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    BotArmyLibraryRuntime.Tracing.with_consumer_span(msg.topic, Map.get(msg, :headers), fn ->
      Logger.debug("[IncidentResponder] Received NATS message on subject: #{msg.topic}")
      answer(msg)
    end)

    {:noreply, state}
  end

  @doc false
  # Route a message to the door that answers it. Total on purpose: a door that raises answers
  # nothing, so the caller waits out its whole budget while the supervisor restarts a process
  # that is subscribed again in two milliseconds. That is how `bridge.incident.list` was silent
  # for two days on 0.5.104 — one unencodable row killed the responder on every request, and
  # from outside the door looked healthy. An error reply is an answer; a crash is a silence
  # wearing a subscription.
  def answer(%{topic: topic} = msg) do
    case topic do
      "bridge.incident.list" -> handle_list_request(msg)
      "bridge.incident.get" -> handle_get_request(msg)
      "dispatcher.retry.confidence" -> handle_confidence_request(msg)
      _ -> :ok
    end
  rescue
    e ->
      Logger.error(
        "[IncidentResponder] #{topic} could not build an answer: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )

      reply(msg, crash_answer(topic))
  end

  @doc false
  # The fleet's error shape for a door this responder could not answer. Public so a test can
  # read it without a broker, and so the sentence and the code cannot drift apart.
  def crash_answer(topic) do
    Reply.error(
      "#{topic} could not build an answer; the fault is in this responder, not in the request",
      :internal_error
    )
  end

  @impl true
  def handle_info({:nats, :disconnected}, state) do
    Logger.warning("[IncidentResponder] Disconnected from NATS, will reconnect")
    Process.send_after(self(), :connect_retry, @reconnect_delay_ms)
    {:noreply, %{state | subscriptions: [], conn: nil}}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    Logger.info("[IncidentResponder] Reconnected to NATS, re-subscribing")
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info(:reconnect, state) do
    {:noreply, state, {:continue, :connect}}
  end

  defp handle_list_request(msg) do
    params =
      case decode_json(msg.body) do
        {:ok, p} -> p
        _ -> %{}
      end

    limit = min(Map.get(params, "limit", 50), 500)
    offset = Map.get(params, "offset", 0)
    bot_name = Map.get(params, "bot_name")
    event_type = Map.get(params, "event_type")
    action_outcome = Map.get(params, "action_outcome")
    since = Map.get(params, "since")

    opts =
      []
      |> add_opt(:limit, limit)
      |> add_opt(:offset, offset)
      |> add_opt(:bot_name, bot_name)
      |> add_opt(:event_type, event_type)
      |> add_opt(:action_outcome, action_outcome)
      |> add_opt(:since, since)

    case IncidentStore.list(opts) do
      {:ok, %{incidents: incidents} = result} ->
        reply(msg, Reply.ok(%{result | incidents: Enum.map(incidents, &incident_json/1)}))

      {:error, reason} ->
        Logger.warning("[IncidentResponder] list failed: #{inspect(reason)}")
        reply(msg, Reply.error("the incident store did not answer", :store_unavailable))
    end
  end

  defp handle_get_request(msg) do
    case decode_json(msg.body) do
      {:ok, params} when is_map(params) ->
        case refuse_unless_named(msg, "bridge.incident.get", params) do
          :ok -> answer_incident(msg, params["id"])
          :refused -> :ok
        end

      {:ok, _not_an_object} ->
        reply(msg, Reply.error("the body is not a JSON object", :invalid_json))

      {:error, _reason} ->
        reply(msg, Reply.error("Invalid JSON in request body", :invalid_json))
    end
  end

  defp answer_incident(msg, incident_id) do
    case IncidentStore.get(incident_id) do
      {:ok, incident} ->
        reply(msg, Reply.ok(%{incident: incident_json(incident)}))

      {:error, :not_found} ->
        reply(msg, Reply.error("Incident not found", :not_found))
    end
  end

  defp handle_confidence_request(msg) do
    case decode_json(msg.body) do
      {:ok, params} when is_map(params) ->
        case refuse_unless_named(msg, "dispatcher.retry.confidence", params) do
          :ok ->
            result = BotArmyDispatcher.IntentEvaluator.get_confidence(params["bot_name"])
            reply(msg, Reply.ok(result))

          :refused ->
            :ok
        end

      {:ok, _not_an_object} ->
        reply(msg, Reply.error("the body is not a JSON object", :invalid_json))

      {:error, _reason} ->
        reply(msg, Reply.error("Invalid JSON in request body", :invalid_json))
    end
  end

  # The fleet's refusal, from this bot's row: `code: "missing_fields"`, a `missing` list, one
  # sentence naming the whole contract, and the `origin` the consumer already recorded.
  defp refuse_unless_named(msg, subject, params) do
    case refusal_for(subject, params) do
      nil ->
        :ok

      body ->
        reply(msg, body)
        :refused
    end
  end

  @doc false
  # A database row is not JSON. `Reply.ok/1` encodes with `Jason.encode!/2`, which raises
  # `Protocol.UndefinedError` on an Ecto struct — so both incident doors killed the responder
  # instead of answering. `__meta__` is Ecto's bookkeeping and never belongs in a reply; the
  # datetimes and the UUID encode as they are.
  def incident_json(%Incident{} = incident) do
    incident |> Map.from_struct() |> Map.drop([:__meta__])
  end

  @doc false
  # The refusal this door answers, or `nil` when the request names everything its row needs.
  # Public so a test can read it without a broker: `reply/2` publishes, and this builds.
  def refusal_for(subject, params) do
    required = Requirements.required(@requires, subject)

    case Requirements.missing(params, required) do
      [] -> nil
      missing -> Requirements.refuse(subject, required, missing)
    end
  end

  defp reply(%{reply_to: nil}, _body), do: :ok

  # `Reply.ok/1` and `Reply.error/2` already build the JSON binary. Encoding it again made
  # every answer on all three doors a JSON *string* holding a JSON object, so a caller had to
  # decode twice and `code`/`missing`/`origin` sat one level deeper than the rest of the fleet's.
  defp reply(%{reply_to: reply_to}, body) when is_binary(body) do
    with {:ok, conn} <-
           GenServer.call(BotArmyLibraryRuntime.NATS.Connection, :get_connection, 5000) do
      headers = BotArmyLibraryRuntime.Tracing.inject_trace_context([])

      Gnat.pub(conn, reply_to, body, headers: headers)
    end
  end

  defp add_opt(opts, _key, nil), do: opts
  defp add_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp decode_json(body) do
    Jason.decode(body)
  end
end
