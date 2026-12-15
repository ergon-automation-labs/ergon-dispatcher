defmodule BotArmyDispatcher.Repo.Migrations.AddTriggeredAtIndexToIncidents do
  use Ecto.Migration

  # `CREATE INDEX CONCURRENTLY` cannot run inside a transaction, and a plain CREATE INDEX on a
  # 3.7 M-row table locks writes for the whole build.
  @disable_ddl_transaction true

  # Measured 2026-12-15 on the shared database, `incidents` holding 3,760,413 rows:
  #
  #   select * from incidents order by triggered_at desc limit 50   -> 29,826 ms
  #       (Parallel Seq Scan + top-N heapsort, no index to walk backwards)
  #   ... after this index                                            ->        0.46 ms
  #
  # `bridge.incident.list` was judged silent on every budget from 12 s to 36 s, and the
  # responder crashed on the count that ran alongside the page. Neither was a slow door with a
  # slow budget: there was no index on the column the list orders by.
  def up do
    execute(
      "CREATE INDEX CONCURRENTLY IF NOT EXISTS incidents_triggered_at_index " <>
        "ON incidents (triggered_at DESC)"
    )
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS incidents_triggered_at_index")
  end
end
