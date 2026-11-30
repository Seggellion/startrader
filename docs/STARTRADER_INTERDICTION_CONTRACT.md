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

### 3. The claim refusal distinguishes the two cases (2026-11-30)

`POST /api/ships/deliver_ship` — the endpoint behind `*claim` — refuses while
`ship_travels.where(completed_at_tick: nil).exists?`, the M03/F-20 guard. A
paused journey satisfies that forever, so an interdicted ship cannot be
claimed. Since combat is how a ship gets interdicted, a player killed in the
interdiction fight meets this refusal, which is how a stopped journey becomes
an abandoned one.

The refusal also discarded its own code: the action raised
`TravelLifecycle::Error.new('in_transit', …)`, but `rescue StandardError`
rendered `api_error_message(e.message)` and dropped `e.code`. The caller got
one English sentence, identical whether the ship lands in minutes or is
stranded until an operator acts.

Observed in production on 2026-11-29: `MaidenAriana`'s Corsair departed Pyro
Gateway at tick 852461 (04:41:07 UTC), was interdicted one tick later at
852462 (04:42:01 UTC), and the bot's `*claim corsair` returned
`{"Status":"error","Message":"","ErrorText":"Ship has an unfinished journey; …"}`.

Now:

* A `TravelLifecycle::Error` rescue preserves the code, so the envelope gains
  `ErrorCode` and `RequiredAction`. They appear only when a code is known, so
  every other error payload from this controller stays byte-identical.
* `ErrorCode` is `interdicted` or `in_transit`, from the same
  `ShipAvailability` constants the status path uses, and `RequiredAction` is
  `resume_interdiction` for the interdicted case.
* `ErrorText` for an in-transit ship is unchanged. For an interdicted ship the
  original sentence is kept as the **prefix** and the resolution is appended,
  so a client already matching that sentence keeps matching.

Cancellation is not a way out either, and never was: `ShipTravel.active` is
`is_paused: false AND arrival_tick >= current_tick`, so an interdicted row
(paused, `arrival_tick = 0`) fails both conditions and `POST /api/cancel`
answers 404 `Active travel not found.` `cleanup_after_cancellation!` would
refuse a paused row anyway. There is no cancel-interdiction endpoint; the only
interdiction verbs are `interdict` and `resume`.

### 4. Deliberately unchanged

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
5. **What a destroyed ship should do to its journey.** Nothing models death.
   An interdicted player can neither travel (422 `interdicted`), claim (422
   `interdicted`, as of this change) nor cancel (404), so resume is the only
   exit — and resume *completes* the journey, flying a destroyed ship to its
   destination with its cargo. The audit already shows resume used that way:
   action 43, 2026-11-30 03:48, reason "ship destroyed". If destruction is
   meant to cost the player the cargo or the trip, an explicit forfeit path is
   needed and resume is the wrong verb. That is a gameplay decision.

## Recurrence after the first clearance

The seven journeys above were resumed on 2026-11-25 between 20:10:27 and
20:11:32 (audit ids 35–41, admin, reason "combat timeout"). It recurred
immediately: action 42 on 2026-11-26, action 43 on 2026-11-30 ("ship
destroyed"), and two journeys were paused again as of 2026-11-30 14:37 —
`MaidenAriana`'s Corsair (travel 5407, 1 d 10 h) and `metaphyzikal1`'s Nomad
(travel 5411, 10 h 52 m), both eligible to resume.

Clearing the backlog does not stop it. Nothing has ever resumed a journey
except an admin or operator, and nothing will until a client acts on
`required_action`.

## Tests

| File | Covers |
|---|---|
| `test/services/ship_availability_test.rb` (new) | All five codes, the resume action, and that departure is still refused with code `interdicted` |
| `test/services/trade_service_test.rb` | Interdicted status payload end to end; an ordinary in-transit ship still reports `in_transit` |
| `test/controllers/api/trades_controller_test.rb` | Same over HTTP, plus that status does not disturb the saved interdiction |
| `test/controllers/api/ships_controller_test.rb` | The claim refusal: `in_transit` keeps its exact old payload, `interdicted` adds the code and resume action and keeps the old sentence as its prefix, and the refusal disturbs neither the ship nor the pause |

The two tests that pin the exact sorted `ship` key list were updated for the
three new keys.

## Read-only diagnosis used

`docs/discovery/stuck_players_readonly.sql` — per-player state, the undelivered
arrival outbox, delivery health per broker, and shard broker routing. Runs in a
`READ ONLY` transaction closed with `ROLLBACK`.
