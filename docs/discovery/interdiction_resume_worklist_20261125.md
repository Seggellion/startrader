# Resume worklist — unresolved interdictions

Captured 2026-11-25 from production (`star-trader`) with
`docs/discovery/interdiction_resume_prep.sql`, a READ ONLY transaction closed
with `ROLLBACK`. Server tick at capture: 842242. Nothing was changed.

**All seven are eligible.** The SQL mirrors `ResumeInterdiction.block_reason`
and `TravelStateContract`, and every one of the seven passes all seven gates:
pause metadata valid, exactly one unfinished journey per ship, ship status
`interdicted`, ship standing at its saved origin, player present and
co-located.

## The list, longest-stranded first

| # | Player | Shard | Ship | Route | Parked | Left to fly | Admin page |
|---|---|---|---|---|---|---|---|
| 1 | kmdr_murr | Seggellion | Aurora CL | MIC-L2 Long Forest Station → Nyx Gateway (Stanton) | 120.9 h | 23.5 min | `/admin/ship_travels/5293` |
| 2 | metaphyzikal1 | Seggellion | Merchantman | Everus Harbor → Terra Gateway (Stanton) | 120.7 h | 13.0 min | `/admin/ship_travels/5297` |
| 3 | HybridAvenger | Shard 703094096 | Aurora CL | Lorville → ARC-L1 Wide Forest Station | 116.5 h | 4.3 min | `/admin/ship_travels/5302` |
| 4 | Quisicalus | Seggellion | C2 | ARC-L5 Yellow Core Station → MIC-L2 Long Forest Station | 79.0 h | 10.3 min | `/admin/ship_travels/5317` |
| 5 | Ac3Nigthmare | Seggellion | Ironclad | Orison → Area 18 | 78.8 h | 12.3 min | `/admin/ship_travels/5322` |
| 6 | Ac3Nigthmare | Ac3Nigthmare | Hull B | Shubin Mining Facility SCD-1 → Area 18 | 72.5 h | 8.0 min | `/admin/ship_travels/5340` |
| 7 | cazzurro | Seggellion | Ironclad | HDMS-Pinewood → Orison | 2.0 h | 8.0 min | `/admin/ship_travels/5371` |

Rows 5 and 6 are the same player on two different ships and two different
shards. Each has exactly one unfinished journey, so they are independent
resumes, not a duplicate.

"Left to fly" is `remaining_ticks_from_arrival` at 15 s/tick — the time the
journey had left when it was stopped. `resume!` restores exactly that, so no
one is credited or penalised for the time parked.

## How to run it

For each row, in order:

1. Open the admin page. Loading it calls `ResumeInterdiction.review`, which
   mints a signed token valid for **30 minutes**.
2. Enter a reason of 3–1000 characters. It is stored on the audit row.
3. Submit. The service re-checks every gate under a row lock, calls `resume!`,
   and writes a `TravelResumeAction` with full before/after state.

Do them in one sitting. The token carries a fingerprint over the travel row,
its `updated_at`, the ship's status and location, and the player's location, so
if a player moves — which a single `*status` call can do — the submit is
refused as `stale_review` and you reload the page for a fresh token. A repeat
submit for the same journey and interdiction cycle is a no-op that returns the
original action, so a double-click cannot double-resume.

## After the resume

No further action. `Tick.increment!` runs `ShipArrivalJob` every tick, which
sweeps `arrival_tick <= current_tick AND arrival_tick <> 0 AND NOT is_paused`
and completes the arrival, then flushes the outbox via
`TravelArrivalDispatchJob`. At 15 s/tick the longest of these arrives about
24 minutes after its resume.

Arrival notices will reach the bot: all seven journeys are on the `dev` broker,
which is healthy — 227 events, **0 pending**, last send 2026-11-25 17:06:05.

Note for context: HybridAvenger also owns one of the five arrival events stuck
on the broken `prod` broker (5943 attempts, last successful send 2026-11-05
15:14). That is an older, unrelated journey. This resume is not affected by it,
and replaying those 20-day-old prod events is a separate decision.

## Why these accumulated

The last resume of any kind was 2026-11-16 15:50:47 (audit id 34, admin,
reason "broken"). Row 1 was stopped 27 minutes later. Every resume in the
history is an admin or operator action — nothing automated has ever resumed a
journey, and nothing will. See `docs/STARTRADER_INTERDICTION_CONTRACT.md`:
clearing this backlog does not stop it recurring.
