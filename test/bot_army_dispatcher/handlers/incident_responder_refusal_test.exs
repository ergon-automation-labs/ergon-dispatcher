defmodule BotArmyDispatcher.Handlers.IncidentResponderRefusalTest do
  @moduledoc """
  The two doors on this responder that answered a missing field in their own words.

  `bridge.incident.get` said `"Missing required field: id" :missing_field` and
  `dispatcher.retry.confidence` said the same about `bot_name`. A caller that wanted to show
  "you forgot the incident" had to know which door it had asked, and a body that was JSON but
  not an object (`[]`, `"x"`) was answered "Missing required field: id" — a statement about a
  field the body never had a shape to hold.

  Now the fields are rows in one table and the refusal is the fleet's: `code:
  "missing_fields"`, a `missing` list, one sentence naming the whole contract, and an `origin`
  for whoever asked (the consumer records the sender inside `Tracing.with_consumer_span`).
  """
  use ExUnit.Case, async: true
  @moduletag :nats

  alias BotArmyDispatcher.Handlers.IncidentResponder

  defp refusal(subject, params) do
    subject |> IncidentResponder.refusal_for(params) |> Jason.decode!()
  end

  describe "a request that lacks a field is refused by name" do
    test "bridge.incident.get names the id it was not given" do
      body = refusal("bridge.incident.get", %{})

      assert body["ok"] == false
      assert body["code"] == "missing_fields"
      assert body["missing"] == ["id"]
      assert body["error"] == "bridge.incident.get needs id; missing: id"
    end

    test "dispatcher.retry.confidence names the bot it was not given" do
      body = refusal("dispatcher.retry.confidence", %{})

      assert body["missing"] == ["bot_name"]

      assert body["error"] ==
               "dispatcher.retry.confidence needs bot_name; missing: bot_name"
    end

    test "a blank or whitespace value is missing, not a name" do
      for value <- ["", "   ", "\n\t"] do
        body = refusal("bridge.incident.get", %{"id" => value})

        assert body["code"] == "missing_fields", "id #{inspect(value)} was accepted"
        assert body["missing"] == ["id"]
      end
    end

    test "a request that names its field is not refused" do
      assert IncidentResponder.refusal_for("bridge.incident.get", %{"id" => "inc-1"}) == nil

      assert IncidentResponder.refusal_for("dispatcher.retry.confidence", %{
               "bot_name" => "gtd"
             }) == nil
    end
  end

  describe "the advertised contract" do
    test "every door carries its row, and a door that needs nothing says so" do
      by_subject = Map.new(IncidentResponder.subjects(), &{&1.subject, &1.required})

      assert by_subject == %{
               "bridge.incident.list" => [],
               "bridge.incident.get" => ["id"],
               "dispatcher.retry.confidence" => ["bot_name"]
             }
    end
  end

  describe "the refusal says who asked" do
    test "an undeclared sender is null, never a guess" do
      assert refusal("bridge.incident.get", %{})["origin"] == %{"bot" => nil, "node" => nil}
    end

    test "a sender the consumer already recorded is named" do
      BotArmyLibraryRuntime.Correlation.remember([
        {"x-source-bot", "surface_discord"},
        {"x-source-node", "air"}
      ])

      on_exit(fn -> BotArmyLibraryRuntime.Correlation.remember([]) end)

      assert refusal("bridge.incident.get", %{})["origin"] == %{
               "bot" => "surface_discord",
               "node" => "air"
             }
    end
  end
end
