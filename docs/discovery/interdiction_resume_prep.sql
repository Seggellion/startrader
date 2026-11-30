-- Resume worklist for unresolved interdictions. READ ONLY: writes nothing and
-- ends in ROLLBACK, so it is safe to run against production at any time.
--
-- Mirrors ResumeInterdiction.block_reason (app/services/resume_interdiction.rb:15)
-- and TravelStateContract (lib/travel_state_contract.rb) in SQL, so the
-- "verdict" column predicts what the admin review page will say. That page
-- remains the authority: it re-checks under a row lock and binds the decision
-- to a fingerprint, so anything that moves between this query and the submit is
-- refused as stale_review.
--
-- Run: heroku pg:psql -a star-trader -f docs/discovery/interdiction_resume_prep.sql

BEGIN;
SET TRANSACTION READ ONLY;

\pset null '(null)'
\pset format wrapped

-- The shared classifier, defined once and interpolated into the two queries
-- below, because a READ ONLY transaction cannot create a temporary view.
\set base 'WITH clock AS (SELECT current_tick, COALESCE(NULLIF((SELECT value FROM settings WHERE key = ''seconds_per_tick'' LIMIT 1), '''')::numeric, 15) AS secs_per_tick FROM ticks ORDER BY id LIMIT 1), paused AS (SELECT t.id, t.travel_guid, t.user_ship_id, t.departure_tick, t.arrival_tick, t.paused_at_tick, t.remaining_ticks_from_arrival, t.interdiction_count, t.last_interdicted_tick, t.completed_at_tick, t.is_paused, t.rabbitmq_environment, t.from_location_id, fl.name AS origin_name, tl.name AS destination_name, us.guid AS ship_guid, us.status AS ship_status, us.location_name AS ship_location, sp.model AS ship_model, u.username AS player, sh.name AS shard_name, COALESCE(NULLIF(((su.last_location #>> ''{}'')::jsonb) ->> ''name'', ''''), NULLIF(((su.last_location #>> ''{}'')::jsonb) ->> ''location_name'', '''')) AS player_location, (SELECT count(*) FROM ship_travels o WHERE o.user_ship_id = t.user_ship_id AND o.completed_at_tick IS NULL) AS unfinished_count FROM ship_travels t JOIN user_ships us ON us.id = t.user_ship_id LEFT JOIN ships sp ON sp.id = us.ship_id LEFT JOIN users u ON u.id = us.user_id LEFT JOIN shard_users su ON su.id = us.shard_user_id LEFT JOIN shards sh ON sh.id = us.shard_id LEFT JOIN locations fl ON fl.id = t.from_location_id LEFT JOIN locations tl ON tl.id = t.to_location_id WHERE t.is_paused = true AND t.completed_at_tick IS NULL), judged AS (SELECT p.*, c.current_tick, c.secs_per_tick, (p.is_paused AND p.completed_at_tick IS NULL AND p.departure_tick IS NOT NULL AND p.departure_tick >= 0 AND p.paused_at_tick IS NOT NULL AND p.paused_at_tick >= p.departure_tick AND p.remaining_ticks_from_arrival IS NOT NULL AND p.remaining_ticks_from_arrival >= 0 AND COALESCE(p.interdiction_count, 0) > 0 AND p.last_interdicted_tick = p.paused_at_tick) AS valid_pause FROM paused p CROSS JOIN clock c), reasoned AS (SELECT j.*, CASE WHEN j.arrival_tick IS NULL OR j.arrival_tick < 0 OR j.departure_tick IS NULL OR j.departure_tick < 0 OR NOT j.valid_pause THEN ''needs review: invalid timing or pause metadata'' WHEN j.unfinished_count <> 1 THEN ''needs review: multiple unfinished journeys'' WHEN j.ship_status IS DISTINCT FROM ''interdicted'' THEN ''needs review: ship status differs'' WHEN j.from_location_id IS NULL OR j.origin_name IS NULL THEN ''needs review: saved origin missing'' WHEN j.ship_location IS DISTINCT FROM j.origin_name THEN ''needs review: ship not at saved origin'' WHEN j.player_location IS NULL THEN ''needs review: player location unknown'' WHEN j.player_location IS DISTINCT FROM j.ship_location THEN ''needs review: player not with ship'' ELSE ''ELIGIBLE'' END AS verdict FROM judged j)'

\echo ''
\echo '== 1. Resume worklist, longest-stranded first =='
:base
SELECT row_number() OVER (ORDER BY paused_at_tick, id) AS n,
       verdict,
       player,
       shard_name AS shard,
       ship_model AS ship,
       origin_name || ' -> ' || destination_name AS route,
       current_tick - paused_at_tick AS ticks_parked,
       round((current_tick - paused_at_tick) * secs_per_tick / 3600.0, 1) AS hrs_parked,
       remaining_ticks_from_arrival AS ticks_left,
       round(GREATEST(remaining_ticks_from_arrival, 1) * secs_per_tick / 60.0, 1) AS mins_to_arrive,
       interdiction_count AS cycle,
       '/admin/ship_travels/' || id AS admin_page
  FROM reasoned ORDER BY paused_at_tick, id;

\echo ''
\echo '== 2. State detail (cross-check, and for the audit reason field) =='
:base
SELECT id AS travel_id, player, ship_guid, travel_guid,
       ship_status, ship_location, player_location, origin_name,
       departure_tick AS dep, paused_at_tick AS paused,
       arrival_tick AS arr, remaining_ticks_from_arrival AS rem,
       unfinished_count AS unfinished, rabbitmq_environment AS broker, verdict
  FROM reasoned ORDER BY paused_at_tick, id;

\echo ''
\echo '== 3. Recent resume history (who last did one, and when) =='
SELECT id, actor_kind, actor_label, resumed_at_tick, remaining_ticks,
       arrival_tick, created_at, left(reason, 50) AS reason
  FROM travel_resume_actions ORDER BY id DESC LIMIT 10;

\echo ''
\echo '== 4. Arrival outbox health by broker (will a resumed arrival be delivered?) =='
SELECT rabbitmq_environment AS broker, count(*) AS events,
       count(*) FILTER (WHERE sent_at IS NULL) AS pending,
       max(attempts) AS max_attempts, max(sent_at) AS last_sent, min(next_attempt_at) AS next_retry
  FROM travel_arrival_events GROUP BY 1 ORDER BY 1;

ROLLBACK;
