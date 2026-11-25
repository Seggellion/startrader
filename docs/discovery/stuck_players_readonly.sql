-- Read-only diagnosis for reportedly stuck players (metaphyzikal*, cazzurro*).
-- Safe: wrapped in a READ ONLY transaction and closed with ROLLBACK.
-- Run: heroku pg:psql -a star-trader -f docs/discovery/stuck_players_readonly.sql
BEGIN;
SET TRANSACTION READ ONLY;
SET LOCAL statement_timeout = '15s';

\echo '== 0. identity: release-independent snapshot'
SELECT current_database(), now() AS snapshot_time,
       current_setting('transaction_read_only') AS read_only;

\echo '== 1. the two players: ship vs player location, status, shard, broker default'
SELECT u.username, u.id AS user_id, su.id AS shard_user_id,
       sh.id AS shard_id, sh.name AS shard_name,
       us.id AS user_ship_id, us.status AS ship_status,
       us.location_name AS ship_location,
       CASE WHEN jsonb_typeof(su.last_location) = 'object'
              THEN COALESCE(su.last_location->>'name', su.last_location->>'location_name')
            WHEN jsonb_typeof(su.last_location) = 'string'
              THEN su.last_location #>> '{}' END AS player_location,
       su.location_source, su.location_updated_at,
       (SELECT value FROM settings s
         WHERE s.key = 'gate_rabbitmq_default_shard_' || sh.id) AS shard_broker_default
  FROM users u
  JOIN shard_users su ON su.user_id = u.id
  LEFT JOIN shards sh ON sh.id = su.shard_id
  LEFT JOIN user_ships us ON us.shard_user_id = su.id
 WHERE u.username ILIKE 'metaphyzikal%' OR u.username ILIKE 'cazzurro%'
 ORDER BY u.username, us.id;

\echo '== 2. their journeys: unfinished first, then most recent'
SELECT u.username, t.id AS travel_id, t.user_ship_id, t.ship_travel_type,
       f.name AS origin, d.name AS destination,
       t.departure_tick, t.arrival_tick, t.completed_at_tick,
       t.is_paused, t.remaining_ticks_from_arrival,
       t.rabbitmq_environment, t.updated_at,
       (SELECT current_tick FROM ticks ORDER BY id LIMIT 1) AS current_tick
  FROM ship_travels t
  JOIN user_ships us ON us.id = t.user_ship_id
  JOIN users u ON u.id = us.user_id
  LEFT JOIN locations f ON f.id = t.from_location_id
  LEFT JOIN locations d ON d.id = t.to_location_id
 WHERE u.username ILIKE 'metaphyzikal%' OR u.username ILIKE 'cazzurro%'
 ORDER BY (t.completed_at_tick IS NULL) DESC, t.id DESC
 LIMIT 20;

\echo '== 3. their receipts: a stuck pending receipt blocks the next command'
SELECT u.username, r.id, r.travel_guid, r.outcome, r.completed_at_tick,
       r.travel_snapshot->>'rabbitmq_environment' AS broker,
       r.request_context->>'kind' AS kind, r.created_at, r.updated_at
  FROM travel_request_receipts r
  JOIN user_ships us ON us.id = r.user_ship_id
  JOIN users u ON u.id = us.user_id
 WHERE u.username ILIKE 'metaphyzikal%' OR u.username ILIKE 'cazzurro%'
 ORDER BY r.id DESC LIMIT 20;

\echo '== 4. UNDELIVERED arrival notifications (the outbox) - who and which broker'
SELECT e.id, e.rabbitmq_environment, e.attempts, e.last_error_class,
       e.created_at, e.next_attempt_at,
       e.payload->'fields'->>6 AS username_in_payload,
       e.payload->'fields'->>10 AS origin_in_payload,
       e.payload->'fields'->>11 AS destination_in_payload
  FROM travel_arrival_events e
 WHERE e.sent_at IS NULL
 ORDER BY e.id;

\echo '== 5. arrival delivery health by broker'
SELECT rabbitmq_environment,
       count(*) AS total,
       count(*) FILTER (WHERE sent_at IS NULL) AS pending,
       max(attempts) FILTER (WHERE sent_at IS NULL) AS max_attempts,
       max(sent_at) AS last_successful_delivery
  FROM travel_arrival_events
 GROUP BY 1 ORDER BY 1;

\echo '== 6. broker routing settings per shard (missing row => global default prod)'
SELECT sh.id, sh.name,
       (SELECT value FROM settings s WHERE s.key = 'gate_rabbitmq_default_shard_' || sh.id) AS gate_default,
       (SELECT count(*) FROM shard_users su WHERE su.shard_id = sh.id) AS members
  FROM shards sh ORDER BY sh.id;

\echo '== 7. tick health'
SELECT running, failure_count, last_tick_error_class, last_tick_completed_at
  FROM tick_controls ORDER BY id LIMIT 1;

ROLLBACK;
