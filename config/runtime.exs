import Config

# The salt-rendered config file has to be put somewhere before it can be read: the launchd
# wrapper deliberately skips sourcing an Elixir `%{}` file (it is not shell), and
# `ConfigLoader.get/2` reads `:config_data` from this app's env and then `System.get_env/1` —
# so without these two lines every pillar knob in this file is inert and the release quietly
# runs on its compiled defaults. Measured across the fleet 2026-10-24 (gtd 33c845f5): on
# wife_care the file named the 27B for the press and the running VM answered `nil`, so the
# press silently used the 4B. A bot that reads `ConfigLoader` without loading it reads
# nothing. Guarded off `:test` because a test run has no rendered file and no business
# reading the node's credentials.
if config_env() != :test do
  config_data = BotArmyLibraryRuntime.ConfigLoader.load_config()
  Application.put_env(:bot_army_library_runtime, :config_data, config_data)
end

# Guarded to dev/prod only. Unguarded, this unconditionally overrode
# config/test.exs's bot_army_dispatcher_test database with the (differently
# named) DATABASE_* env vars below, defaulting to "bot_army_dispatcher" on
# port 30003 with no _test suffix — so any `mix test`/`mix run` invocation
# that didn't happen to export those exact var names landed on whatever
# runtime.exs pointed at instead of the safe test database.
if config_env() != :test do
  alias BotArmyLibraryRuntime.Ecto.RuntimeDbConfig

  # One shared three-tier resolver (BOT_ARMY_DISPATCHER_DB_* > DATABASE_* >
  # hardcoded default) instead of a hand-rolled `||` chain per field — that's
  # exactly what caused the dispatcher incident: hostname/port skipped the
  # bot-specific tier that database: already checked, because each field's
  # chain was written out separately and drifted.
  db_config =
    RuntimeDbConfig.resolve("BOT_ARMY_DISPATCHER", database: "bot_army_dispatcher", port: 30003)

  config :bot_army_dispatcher,
         BotArmyDispatcher.Repo,
         Keyword.put(db_config, :pool_size, RuntimeDbConfig.pool_size("BOT_ARMY_DISPATCHER", 5))

  # Learning library configuration (uses same database as this bot)
  config :bot_army_library_learning, ecto_repos: [BotArmyLearning.Repo]

  config :bot_army_library_learning,
         BotArmyLearning.Repo,
         db_config
         |> Keyword.put(:pool_size, RuntimeDbConfig.pool_size("BOT_ARMY_DISPATCHER", 15))
         |> Keyword.put(:migrations_paths, ["priv/repo/migrations"])
end

config :bot_army_dispatcher,
  factory_fixer_routing_enabled:
    String.downcase(
      BotArmyLibraryRuntime.ConfigLoader.get("DISPATCHER_FACTORY_FIXER_ROUTING_ENABLED", "true")
    ) in [
      "1",
      "true",
      "yes"
    ]
