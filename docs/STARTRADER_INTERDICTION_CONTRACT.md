# Interdiction status contract

Recorded 2026-11-25. Server-side change only; no migration, no gameplay change,
no production data touched.

## Why

Seven players were stopped indefinitely in production, the oldest since
2026-11-16 (`kmdr_murr`, `metaphyzikal1`), the newest the same day this was
written (`cazzurro`). Every one had the same shape: an unfinished `ship_travels`
row with `is_paused = true`, the `arrival_tick = 0` sentinel, `user_ships.status
= 'interdicted'`, and a `pending` travel receipt.

Nothing resumes an interdiction on its own, and that is deliberate:

* `TickRunner#run_once!` only increments the clock.
* `ShipAvailability#process_due_arrival!` filters `is_paused: false` and
  `.where.not(arrival_tick: 0)`, so lazy arrival skips a paused journey.
* The playbook requires an interdicted ship to "remain blocked until the
  existing interdiction is resolved through supported lifecycle rules", and the
  discovery notes say "Do not automatically resume players to satisfy a
  constraint."

So the 422 `interdicted` refusal on a new departure is correct. The defect was
in **reporting**: a client could not tell a stopped ship from a flying one, and
nothing named the resolution. All 16 historical resumes were performed by an
admin or operator; the last was 2026-11-16 15:50:47, and the backlog begins 27
minutes later.

### What the old payload told a polling client

For an interdicted ship, `POST /api/status` reported:

| Key | Old value | Problem |
|---|---|---|
| `ship_status` | `"in_transit"` | Contradicted `user_ships.status = 'interdicted'` |
| `message` | `"Ship is currently in transit."` | Same contradiction, and this is the string a bot relays to chat |
| `ship.time_remaining` | `0` | Correct by decision Q6, but reads as "arrived" |
| `ship.unavailable_reason` | interdiction prose | Accurate, but only discoverable by parsing prose |

A client reading the prominent keys saw a ship "in transit" with zero seconds
left — indistinguishable from a journey that failed to clear — and retried
travel. That retry loop is visible in production: two `POST /api/ship_travel`
responses of 422 at 16:34:04 and 16:41:46 UTC on 2026-11-25.

## What changed

### 1. `ship_status` and `message` now agree with the stored ship status

`TradeService.status_response_for` branched on `active_travel` and hardcoded
`in_transit`. It now distinguishes a paused journey and reuses
`availability.reason`, so the response no longer contradicts `user_ships.status`
or its own `ship.unavailable_reason`.

This is the one change to an existing value. A client string-matching
`"Ship is currently in transit."` will see new text for an interdicted ship
only; an ordinary in-transit ship is unchanged.

### 2. Structured keys, so nothing has to parse prose (additive)

`ShipAvailability::Result` gained `reason_code`, `interdicted` and
`required_action`, derived once in `ShipAvailability.unavailable_code` so the
status and travel reason builders — which keep their own wording — cannot drift
apart on meaning again.

`unavailable_code` is one of:

| Code | Meaning |
|---|---|
| `interdicted` | Stopped mid-journey. Needs an explicit resume or it never moves. |
| `in_transit` | Still flying; wait for arrival. |
| `player_location_unknown` | Player location not initialized. |
| `ship_location_unknown` | Ship location not initialized. |
| `location_mismatch` | Player is not beside this ship. |
| `null` | Ship is available. |

`required_action` is `resume_interdiction` when `unavailable_code` is
`interdicted`, otherwise `null`.

New keys on `ship`: `unavailable_code`, `interdicted`, `required_action`.
New keys on each `ships[]` entry: those three plus `travel_state` and
`remaining_travel_seconds`, giving per-ship parity so a multi-ship player can
see which specific ship is stopped. `metaphyzikal1` has five ships across two
shards, which is why the per-ship list matters.

### 3. Deliberately unchanged

* `ship.time_remaining` still reports `0` for a paused journey (decision Q6).
  `ship.remaining_travel_seconds` and `travel.time_remaining` carry the truth.
* `in_transit` stays `true` for a paused journey in `/api/status`: the journey
  is unfinished. Note `GET /api/location/:user_ship_id` reports
  `in_transit: false, paused: true` for the same ship — the opposite polarity.
  Both are pre-existing; `travel_state` is the unambiguous key on either.
* `ShipAvailability#validate_usable!` still raises code `location_mismatch` for
  the non-transit cases even where `reason_code` is more specific. Changing a
  thrown error code would break clients switching on it, so the travel-path
  codes are untouched.
* Blocking behaviour. An interdicted ship is still refused departure with code
  `interdicted`, asserted in `test/services/ship_availability_test.rb`.

## What this does and does not fix

It makes the stopped state unambiguous and machine-readable, and it names the
resolution. It does **not** by itself unstick anyone: the bot still has to act
on `required_action` by calling `POST /api/user_ships/:guid/resume`, which
already exists and accepts all seven current journeys.

Still open, and not addressed here:

1. **No push notification.** `ShipArrival` is the only outbound event type
   (`TravelArrivalEvent`, created solely in `ShipTravelArrivalProcessor`).
   Nothing tells the bot an interdiction happened; it only learns by polling.
   Adding a `ShipInterdicted` event needs a new table — the existing outbox has
   a unique index on `travel_guid` — plus bot-side support for a new positional
   message type, so it is a separate, owner-authorized change.
2. **No player-facing command.** `Api::CommandsController` exposes only
   `travel`, `buy` and `sell`, and the playguide never mentions interdiction.
   Whether a player may self-resume is a gameplay decision, not a contract one.
3. **The seven stuck journeys.** All are eligible (`ResumeInterdiction` reports
   no block reason; player and ship co-located, pause metadata valid, one
   unfinished journey each). Resuming them is an owner decision and was not done
   here.
4. **Production RabbitMQ outage**, unrelated to these players and pre-existing
   since 2026-11-05 15:14 UTC. Five prod arrival events pending, retrying every
   300 s; affects `MaidenAriana` and `HybridAvenger`.

## Tests

| File | Covers |
|---|---|
| `test/services/ship_availability_test.rb` (new) | All five codes, the resume action, and that departure is still refused with code `interdicted` |
| `test/services/trade_service_test.rb` | Interdicted status payload end to end; an ordinary in-transit ship still reports `in_transit` |
| `test/controllers/api/trades_controller_test.rb` | Same over HTTP, plus that status does not disturb the saved interdiction |

The two tests that pin the exact sorted `ship` key list were updated for the
three new keys.

## Read-only diagnosis used

`docs/discovery/stuck_players_readonly.sql` — per-player state, the undelivered
arrival outbox, delivery health per broker, and shard broker routing. Runs in a
`READ ONLY` transaction closed with `ROLLBACK`.
