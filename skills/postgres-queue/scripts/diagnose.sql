-- Read-only health check for a Postgres queue table.
-- Usage: psql "$DATABASE_URL" -X -v queue=public.jobs -f diagnose.sql
-- Seeing other users' sessions requires pg_read_all_stats (or pg_monitor).
\set ON_ERROR_STOP on
\if :{?queue}
\else
  \set queue public.jobs
\endif
\pset null '-'

\echo
\echo '== Queue table: dead tuples vs. autovacuum trigger point =='
WITH t AS (
  SELECT c.oid, c.reltuples, c.reloptions,
         (SELECT option_value FROM pg_options_to_table(c.reloptions)
           WHERE option_name = 'autovacuum_vacuum_threshold')    AS thr,
         (SELECT option_value FROM pg_options_to_table(c.reloptions)
           WHERE option_name = 'autovacuum_vacuum_scale_factor') AS sf
  FROM pg_class c WHERE c.oid = :'queue'::regclass
)
SELECT s.n_live_tup, s.n_dead_tup,
       round(coalesce(t.thr, current_setting('autovacuum_vacuum_threshold'))::numeric
         + coalesce(t.sf, current_setting('autovacuum_vacuum_scale_factor'))::numeric
         * greatest(t.reltuples, 0)::numeric)               AS autovacuum_at,
       date_trunc('second', now() - s.last_autovacuum)      AS since_autovacuum,
       date_trunc('second', now() - s.last_vacuum)          AS since_manual_vacuum,
       s.autovacuum_count,
       pg_size_pretty(pg_table_size(t.oid))                 AS table_size,
       t.reloptions
FROM t JOIN pg_stat_all_tables s ON s.relid = t.oid;

\echo '== Indexes on the queue table =='
SELECT indexrelid::regclass AS index, idx_scan,
       pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_stat_all_indexes WHERE relid = :'queue'::regclass
ORDER BY pg_relation_size(indexrelid) DESC;

\echo '== What is holding the MVCC horizon (oldest first) =='
\echo '   Run this several times: same pid = one long transaction,'
\echo '   changing pids with xid_age never near 0 = overlapping queries.'
SELECT * FROM (
  SELECT 'session' AS holder, pid::text AS id, usename::text AS who, state,
         greatest(age(backend_xmin), age(backend_xid)) AS xid_age,
         date_trunc('second', clock_timestamp() - xact_start) AS open_for,
         left(regexp_replace(query, '\s+', ' ', 'g'), 80) AS detail
  FROM pg_stat_activity
  WHERE datname = current_database() AND pid <> pg_backend_pid()
    AND backend_type <> 'autovacuum worker'
    AND (backend_xmin IS NOT NULL OR backend_xid IS NOT NULL)
  UNION ALL
  SELECT 'replication slot', slot_name::text, NULL,
         CASE WHEN active THEN 'active' ELSE 'INACTIVE' END,
         age(xmin), NULL, slot_type
  FROM pg_replication_slots WHERE xmin IS NOT NULL
  UNION ALL
  SELECT 'standby feedback', pid::text, usename::text, state,
         age(backend_xmin), NULL, application_name
  FROM pg_stat_replication WHERE backend_xmin IS NOT NULL
  UNION ALL
  SELECT 'prepared transaction', gid, owner::text, 'prepared',
         age(transaction), date_trunc('second', clock_timestamp() - prepared), NULL
  FROM pg_prepared_xacts WHERE database = current_database()
) h
ORDER BY xid_age DESC NULLS LAST
LIMIT 20;

\echo '== Relevant settings =='
SELECT name, setting, unit FROM pg_settings
WHERE name IN ('server_version', 'autovacuum', 'autovacuum_naptime',
  'autovacuum_max_workers', 'autovacuum_vacuum_threshold',
  'autovacuum_vacuum_scale_factor', 'autovacuum_vacuum_cost_delay',
  'autovacuum_vacuum_cost_limit', 'statement_timeout',
  'idle_in_transaction_session_timeout', 'transaction_timeout',
  'hot_standby_feedback')
ORDER BY name;
