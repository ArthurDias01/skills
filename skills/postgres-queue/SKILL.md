---
name: postgres-queue
description: Design, review, and troubleshoot job queues stored in Postgres tables, with a focus on keeping vacuum ahead of dead tuples when the queue shares a database with other workloads. Use this skill whenever someone is building or changing a Postgres-backed queue, jobs/tasks/outbox table, or worker that polls with FOR UPDATE SKIP LOCKED; uses or tunes a library that does this (Que, pg-boss, Graphile Worker, River, Oban, Solid Queue, GoodJob, pgmq); or reports symptoms such as slow job claims, a growing backlog, rising n_dead_tup, table or index bloat, autovacuum "not working", or long-running/analytics queries hurting a queue, even if they never say "MVCC" or "vacuum". Also use it when deciding whether to put a queue in Postgres at all. Not for general Postgres reviews, index audits or connection-pool problems with no queue involved.
---

# Postgres queues

## The model to reason from

Queue rows are inserted, read once and deleted. The table stays small while its throughput is huge, and every delete (or update) leaves a dead tuple. The claim query, `ORDER BY run_at LIMIT n`, starts at the oldest end of the index, which is exactly where the dead entries pile up, so claims slow down as dead tuples grow.

Vacuum can only remove a dead tuple that no open snapshot might still need. The oldest one sets the cutoff, the **MVCC horizon**. This gives a useful estimate:

> dead tuples vacuum cannot remove ≈ queue churn per second × age in seconds of the oldest snapshot

At 800 jobs/s, a 2-minute report retains about 96,000 dead tuples however aggressively autovacuum is tuned. So the queue's health usually depends on *other* queries in the same database, and there are two separate failure modes with different fixes:

| | Vacuum is **blocked** | Vacuum is **too slow or infrequent** |
|---|---|---|
| Cause | Something holds the horizon back | Thresholds, naptime or cost limits |
| Sign | `VACUUM VERBOSE` reports many tuples "dead but not yet removable" | That number is near 0, yet `n_dead_tup` is high between runs |
| Fix | Shorten, cap or move the other workload | Per-table autovacuum settings |

Work out which one applies before recommending anything. Tuning autovacuum does nothing when vacuum is blocked, and it is the most common wrong answer.

**Overlap is as bad as length.** Three 40-second queries staggered by 20 seconds each look harmless and pass every timeout, but one is always open. The horizon still moves, but it never catches up to the present, so there is always a floor of unremovable tuples. Run one at a time, and the horizon jumps to "now" at each handover, giving vacuum a window to clear everything.

If the problem turns out not to involve the queue (unused indexes, connection churn, bulk retention deletes), the `review-postgres-mistakes` skill from the same collection covers that, if it is installed.

## Diagnosing a struggling queue

1. Run the bundled read-only script (adjust connection and table name):
   ```bash
   psql "$DATABASE_URL" -X -v queue=public.jobs -f scripts/diagnose.sql
   ```
   It shows dead tuples against the autovacuum trigger point, relevant settings, and everything holding the horizon. Without database access, give the user the script and ask for the output.
2. Run it several times over a minute or two. One snapshot cannot tell these apart:
   - same pid, growing age: one long or abandoned transaction
   - different pids, age never near zero: overlapping queries
   - a replication slot, standby or prepared transaction: not a query at all, so timeouts will not help
3. If still unsure, `VACUUM (VERBOSE) public.jobs;` settles blocked versus slow. It does not block reads or writes, but it does use I/O, so check first on a loaded production system.
4. Compare the oldest age × churn with the observed dead tuples. If the numbers are far apart, there is another cause.

**What holds the horizon** (measured on Postgres 16; useful when reading the output):

| Session | Holds it? |
|---|---|
| Any running statement, including a plain `SELECT` | Yes, while it runs |
| Idle in transaction after a write or `SELECT ... FOR UPDATE` | Yes, through its transaction ID |
| Idle in transaction, `REPEATABLE READ` or stricter (`pg_dump`, for example) | Yes |
| Idle in transaction, `READ COMMITTED`, only plain reads so far | No, but fix it anyway: one write changes the answer |
| A statement *waiting* for a lock, including `pg_advisory_lock()` | Yes |

Workers count too: a worker holding a claimed job open for 30 seconds holds the horizon for 30 seconds.

**During an incident**, ending the blocking session is usually the quickest relief: `pg_cancel_backend(pid)` for a running query, `pg_terminate_backend(pid)` for an idle transaction. That kills someone's work, so show the user what the session is and get their go-ahead. Never drop a replication slot without confirming that its consumer is gone. Once the horizon is released, vacuum the table. If claims remain slow, the index may have stayed bloated: `REINDEX INDEX CONCURRENTLY idx_jobs_fetch;`.

## Designing the queue

```sql
CREATE TABLE jobs (
  id       bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  run_at   timestamptz NOT NULL DEFAULT now(),
  status   text NOT NULL DEFAULT 'pending',
  attempts int NOT NULL DEFAULT 0,
  payload  jsonb NOT NULL
);

-- Partial, so it only covers claimable rows. Keep other indexes to a minimum:
-- each one collects its own dead entries.
CREATE INDEX idx_jobs_fetch ON jobs (run_at) WHERE status = 'pending';
```

Delete finished jobs instead of marking them done. If history matters, insert it into a separate append-only table.

The main reason to have a queue in Postgres is enqueueing in the same transaction as the business change, so both commit or neither does. Preserve that when reviewing code.

### Choose the claim pattern by how long the work takes

**Work takes milliseconds and only touches this database:** hold the transaction. A failure rolls back and the job becomes visible again.

```sql
BEGIN;
SELECT id, payload FROM jobs
WHERE status = 'pending' AND run_at <= now()
ORDER BY run_at
LIMIT 10
FOR UPDATE SKIP LOCKED;
-- do the work
DELETE FROM jobs WHERE id = ANY($1);
COMMIT;
```

**Work is slow or calls anything external (HTTP, email, an LLM):** do not hold a transaction across it. Take a lease in one short transaction, work with none open, then finish in another. Here the lease is simply `run_at` pushed into the future, so a crashed worker's job reappears by itself.

```sql
-- claim (autocommit)
WITH next AS MATERIALIZED (
  SELECT id FROM jobs
  WHERE status = 'pending' AND run_at <= now()
  ORDER BY run_at
  LIMIT 10
  FOR UPDATE SKIP LOCKED
)
UPDATE jobs j
SET run_at = now() + interval '5 minutes', attempts = attempts + 1
FROM next WHERE j.id = next.id
RETURNING j.id, j.attempts, j.payload;

-- finish; matching attempts stops a worker whose lease expired
-- from deleting a job that someone else has since claimed
DELETE FROM jobs WHERE id = $1 AND attempts = $2;
```

The costs: one more dead tuple per job, and at-least-once delivery, so handlers must be idempotent. Set the lease longer than the slowest job or renew it, and move jobs that exceed a maximum number of attempts to a dead-letter table.

`SKIP LOCKED` and batching are worth having because they cut lock contention and overhead. They do **not** fix dead tuple growth: in the source article's benchmark, both the old and new claim styles ended with about 42,000 dead tuples. Do not present them as the cure for bloat.

### Autovacuum for the queue table

The default threshold scales with table size, which suits a queue badly. Use a fixed trigger:

```sql
ALTER TABLE jobs SET (
  autovacuum_vacuum_scale_factor = 0,
  autovacuum_vacuum_threshold    = 1000,
  autovacuum_vacuum_cost_delay   = 0
);
```

These are starting values. `autovacuum_naptime` (default 1 minute, server-wide) limits how often each database is checked, so at high churn it matters more than the threshold: 800 jobs/s creates 48,000 dead tuples between checks. Lowering it to 10-15 seconds is often reasonable.

## Protecting the queue from other workloads

Vacuum needs regular moments when no old snapshot is open. Duration limits bound how far the horizon falls behind, and concurrency limits create the gaps. Mixed workloads usually need both.

**1. Limit duration, per role.** Never set these globally without checking for migrations, backups and batch jobs.

```sql
ALTER ROLE analytics SET statement_timeout = '60s';
ALTER ROLE analytics SET idle_in_transaction_session_timeout = '10s';
ALTER ROLE analytics SET transaction_timeout = '90s';  -- Postgres 17+
```

Timeouts alone cannot fix overlap, because each query is within its limit.

**2. Limit concurrency of the slow class.** Pick what fits the stack:

- *Pooler:* give the analytics role its own small pool (`pool_size = 1` in PgBouncer). Usually best, since waiting clients queue outside Postgres and hold no snapshot.
- *Connection limit:* `ALTER ROLE analytics CONNECTION LIMIT 1;`. Extra connections fail with SQLSTATE 53300, so the client must retry. Superusers are exempt.
- *Advisory lock:* start the report's transaction with `SELECT pg_try_advisory_xact_lock(<key>)`; on `false`, roll back, wait and retry. Use the `try` form: a blocking `pg_advisory_xact_lock()` holds a snapshot while it waits and recreates the problem.
- *PlanetScale Postgres only:* Database Traffic Control caps a class of queries with a Resource Budget (server share, per-query limit, or maximum concurrent workers), usually targeted by an SQLCommenter tag such as `action=analytics`. Check their current docs for setup.

Every option delays or rejects some queries, so add retries with backoff to the callers. The aim is the same work spread out, not less work. Tell the user that reports will take longer to get through.

**3. Move the workload.** A read replica works, but with `hot_standby_feedback = on` the replica's snapshots hold back the primary's horizon again. With it off, long replica queries may be cancelled instead. A separate database *in the same cluster* also isolates the queue from ordinary queries' horizons, at the price of losing transactional enqueueing.

**Evidence:** in the article's 15-minute test (800 jobs/s, three overlapping 120-second analytics queries), limiting analytics to one at a time was the difference between these results:

| | Unlimited | One at a time |
|---|---|---|
| Backlog | 155,000 jobs | 0 |
| Claim lock time | 300 ms+ | 2 ms |
| Dead tuples at end | 383,000 | 0-23,000, cycling |

This is one vendor benchmark on one small cluster. Use it to show the shape of the problem, not to predict the user's numbers.

## Monitoring

The dangerous failure is quiet: claims get slower and nothing alerts. Suggest alerts on trends in:

- age of the oldest horizon holder (the leading indicator; the others follow it)
- `n_dead_tup` on the queue table, and time since `last_autovacuum`
- p95 claim query latency
- age of the oldest claimable job, which reveals more than queue depth

## When not to use Postgres

Postgres can handle queues of tens of thousands of jobs per second when well tuned, so throughput alone is rarely the reason to leave. Consider a dedicated queue, or a separate Postgres instance, when long snapshots in the same database are unavoidable and cannot be capped or moved, or when transactional enqueueing is not needed. If only the deletes are the problem, time-partitioned tables that are dropped or truncated whole avoid row-level vacuuming.

## Source

Based on [Keeping a Postgres queue healthy](https://planetscale.com/blog/keeping-a-postgres-queue-healthy) (Simeon Griggs, PlanetScale, April 2026). The article covers the failure mode, the benchmarks and Traffic Control. The lease pattern, autovacuum values, portable concurrency limits and diagnostic script are additions.
