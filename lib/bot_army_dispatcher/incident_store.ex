defmodule BotArmyDispatcher.IncidentStore do
  @moduledoc """
  Incident recording and querying interface.

  Records all degradation events (stale, health_degraded, dlq_event) and tracks
  healing outcomes, enabling signal vs noise analysis and root cause identification.
  """

  require Logger
  import Ecto.Query

  alias BotArmyDispatcher.Repo
  alias BotArmyDispatcher.Schemas.Incident

  # A count over the whole incidents table is a second full pass; the page is what the caller
  # asked for. Ten seconds is longer than any page needs and shorter than any caller's budget.
  @count_timeout_ms 10_000

  @doc """
  Record a new degradation incident.

  Returns {:ok, incident} or {:error, changeset}.
  """
  def record(attrs) do
    attrs = Map.put_new(attrs, :triggered_at, DateTime.utc_now())

    %Incident{}
    |> Incident.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Update the most recent pending incident for a bot with outcome.

  Useful for recording healing action results without needing the incident ID.
  """
  def update_most_recent(bot_name, attrs) do
    # `Repo.one/2` returns the row or `nil`; it never returns `{:ok, _}`. The old clauses
    # matched `{:ok, nil}` and `{:ok, incident}`, so every call — found or not found — died with
    # `CaseClauseError` and the healing outcome was never written. The `{:error, _}` clause was
    # unreachable code that made the failure look handled. Measured 2026-12-15: two of the
    # `:stores` tests failed on it, and those tests are excluded from the default run.
    case Repo.one(
           from(i in Incident,
             where: i.bot_name == ^bot_name and is_nil(i.action_outcome),
             order_by: [desc: i.triggered_at, desc: i.inserted_at],
             limit: 1
           )
         ) do
      nil ->
        Logger.warning("[IncidentStore] No pending incident found for #{bot_name}")
        {:error, :not_found}

      incident ->
        incident
        |> Incident.changeset(attrs)
        |> Repo.update()
    end
  rescue
    e ->
      Logger.error("[IncidentStore] Failed to look up pending incident: #{inspect(e)}")
      {:error, {:database_unavailable, Exception.message(e)}}
  end

  @doc """
  Get a single incident by ID.

  Returns {:ok, incident} or {:error, :not_found}.
  """
  def get(id) do
    case Repo.get(Incident, id) do
      nil -> {:error, :not_found}
      incident -> {:ok, incident}
    end
  end

  @doc """
  List incidents with filtering and pagination.

  Options:
    - :bot_name — filter by bot name
    - :event_type — filter by event type (stale, health_degraded, dlq_event)
    - :action_outcome — filter by outcome (pending, success, partial, failure)
    - :limit — results per page (default 50, max 500)
    - :offset — pagination offset (default 0)
    - :since — only incidents triggered after this datetime

  Returns {:ok, %{incidents: [...], total_count: N}}.
  """
  def list(opts \\ []) do
    limit = min(Keyword.get(opts, :limit, 50), 500)
    offset = Keyword.get(opts, :offset, 0)

    query =
      Incident
      |> apply_bot_filter(opts)
      |> apply_event_type_filter(opts)
      |> apply_outcome_filter(opts)
      |> apply_since_filter(opts)
      |> order_by(desc: :triggered_at)

    # The page is the answer; the total is a courtesy. A count here is a second full pass
    # over a table that held 3.76 M rows on 2026-12-15, and it ran *outside* the rescue below:
    # a database hiccup during the count killed the caller instead of returning `{:error, _}`.
    # So the count gets its own timeout and its own rescue, and a page still comes back
    # without it (`total_count: nil` — not zero, which would be a lie about an empty table).
    total_count = count_or_nil(query)

    # CircuitBreakerRepo keeps all/2 raw: it returns the bare list (or raises
    # when the breaker is open). Rescue the raise so this function keeps its
    # {:ok, map}/{:error, reason} contract for callers.
    try do
      incidents = query |> limit(^limit) |> offset(^offset) |> Repo.all()
      {:ok, %{incidents: incidents, total_count: total_count, limit: limit, offset: offset}}
    rescue
      e -> {:error, {:database_unavailable, Exception.message(e)}}
    end
  end

  @doc """
  How many rows the filter matches, or `nil` when the count does not finish in time.

  Public so a test can hand it a query the database will refuse and check the shape of the
  failure: this function must never raise, because its caller's answer is the page.
  """
  def count_or_nil(query) do
    Repo.aggregate(query, :count, timeout: @count_timeout_ms)
  rescue
    e ->
      Logger.warning(
        "[IncidentStore] count did not answer (timeout: #{@count_timeout_ms} ms) and the page " <>
          "is being answered without it: #{Exception.message(e)}"
      )

      nil
  end

  defp apply_bot_filter(query, opts) do
    case Keyword.get(opts, :bot_name) do
      nil -> query
      bot_name -> where(query, [i], i.bot_name == ^bot_name)
    end
  end

  defp apply_event_type_filter(query, opts) do
    case Keyword.get(opts, :event_type) do
      nil -> query
      event_type -> where(query, [i], i.event_type == ^event_type)
    end
  end

  defp apply_outcome_filter(query, opts) do
    case Keyword.get(opts, :action_outcome) do
      nil -> query
      outcome -> where(query, [i], i.action_outcome == ^outcome)
    end
  end

  defp apply_since_filter(query, opts) do
    case Keyword.get(opts, :since) do
      nil -> query
      since -> where(query, [i], i.triggered_at > ^since)
    end
  end
end
