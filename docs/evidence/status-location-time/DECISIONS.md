# Decision register — status / location / time repair

Status values: **PENDING** (no owner answer recorded) · **APPROVED** · **REJECTED** · **DEFAULT** (pre-authorized by the playbook).
Owner answers recorded 2026-11-16 (UTC) in the Claude Code session: P0, P1, P2 and Q1 during M00; Q2, Q3, Q4 and Q6 after M01. Every decision that gates a milestone is now recorded.

## Operational decisions raised in M00

| ID | Question | Recommendation | Status |
|---|---|---|---|
| **P0** | Integration base. Production (v178, `c73b582`) and GitHub `main` (`4f42a56`) have diverged. Build on which line, and how should `main` be reconciled at release? | Build on `c73b582`, as the task branch already is. At M08, merge `origin/main` into the release candidate to bring in `61331ac`/`5576bb0`, test it, then fast-forward GitHub `main` to the release commit and push that SHA to Heroku. Exclude the two unreleased branches on top of v178 (`claude/interdiction-hold-release-prod`, `claude/interdict-endpoint-containment`) unless you say otherwise. Leave the main checkout's branch and dirty files alone. Integrate through a fresh `main` checkout/worktree instead (needs your OK). | APPROVED 2026-11-16 — production line + merge `origin/main` at release; interdiction branches excluded |
| **P1** | Which isolated test database may be used? | Either (a) authorize reuse of the existing limited loopback profile `.env.terminal-test` (used by the v172–v177 repairs), or (b) provide a new `.env.codex` per the README's limited-role recipe. | APPROVED 2026-11-16 — reuse `.env.terminal-test` (loopback, `star_trader_terminal_test`), referenced via `CODEX_ENV_FILE`, never copied |
| **P2** | May read-only production database audits run (aggregate counts only, no identifiers kept)? | Yes, via the reviewed `docs/discovery/read_only_travel_audit.rb` pattern plus the M01 audit task, through a read-only transaction. | APPROVED 2026-11-16 — read-only, aggregate counts only, no identifiers retained |

## Product decisions (playbook §1)

| ID | Question | Context found in M00 | Recommendation | Status |
|---|---|---|---|---|
| **Q1** | Status location during travel / after travel | **v173 (owner-authorized 2026-11-03) already decided this more strictly.** Once a ship or player has *any* journey or receipt, client status location is ignored **permanently**, not only while in flight. That is very likely why status "stopped updating `last_location`" (finding N-01). | Narrow v173's rule. Ignore client location while an **unfinished** (active or interdicted) journey exists. Once journeys are finished, idle `*status` updates apply again. Keep the `stale_location` report for in-flight conflicts. **This reverses part of an earlier owner decision, so it needs your explicit answer.** | APPROVED 2026-11-16 — ignore client location only while an unfinished (active or interdicted) journey exists; idle status updates apply after journeys finish; keep `stale_location` for in-flight conflicts (narrows v173). **Refined 2026-11-16 (Q1 follow-up, owner):** also ignore, for 40 ticks (~10 min) after a journey completes, an idle report naming that just-completed journey's origin. This keeps v173's Ac3 protection against stale reverts. Ships with travel history still refuse identity reassignment (Q4). |
| **Q2** | May Jump name a remote gateway (ship moved there instantly)? | v175 *deliberately kept* "remote named gateway selection". Since v172 the player moves with the ship, so it is now an aligned teleport, not a desync. The live bot sends bare jumps (no gateway name). | Reject when the named gateway is not the ship's current location (playbook default). Low client risk, since the bot sends no gateway. Requires revising the teleport tests. | APPROVED 2026-11-16 — reject: a named gateway must be the ship's actual current location, otherwise 422 with no side effects. Bare jumps are unaffected. The teleport tests are rewritten intentionally. |
| **Q3** | Unknown `shard_uuid` | unchanged since discovery | Normalized lookup, creation guarded for uniqueness, `shard_created` warning. Run a duplicate audit (P2) before any unique index. | APPROVED 2026-11-16 — **refuse unknown shards** (owner chose this over the recommendation). `/api/status` must not create a `Shard`, matching `/api/travel`; shards are created by an admin only. Implementation note: the lookup is case/whitespace-normalized, so a case variant of an existing shard is matched rather than refused. Impact: a brand-new live shard gets an error until an admin creates it, and the tests asserting status shard creation are rewritten. |
| **Q4** | Status reparenting of an existing ship | v173 already refuses it for ships with travel history (`status_identity_conflict`); ships without history can still be reparented | Fail closed for all ships unless there is an explicit, audited transfer workflow | APPROVED 2026-11-16 — **allow, audited** (owner chose this over the playbook's fail-closed default). Ships with no travel history may still be reassigned by status, but every reassignment is logged (`event=user_ship_reparented`, both user ids, no secrets) and reported in the response warnings and admin diagnostics. Ships with travel history keep v173's refusal (`status_identity_conflict`). Justification: explicit owner choice; plausible hull resale and re-registration. |
| **Q5** | Epoch precision | — | Integer seconds | DEFAULT |
| **Q6** | External client compatibility | Bot Jump = `ship_guid` + auth only, no `travel_guid`. Requiring it broke travel at v175, restored at v177. Bot source unavailable. | Never require `travel_guid`. Make all response changes additive. Keep legacy `ship.time_remaining` unchanged and add a separate paused-aware key, unless you can confirm the bot tolerates the change. | APPROVED 2026-11-16 — additive only. `ship.time_remaining` stays byte-identical; a new paused-aware key plus `arrival_at_unix` are added. Never require `travel_guid` (confirmed bot contract: bare jumps). |
| **Q7** | 15 000-credit grant | out of scope | Leave unchanged | DEFAULT (deferred) |

Defaults D1–D6 from the discovery apply as written in the playbook.

## Security containment decisions (M06), owner answers 2026-11-16

| ID | Finding | Decision | Status |
|---|---|---|---|
| **S1** | F-10: `POST /api/increment_tick` unauthenticated; `POST /api/set_tick` crashes | Keep both routes but require `X-Secret-Guid`; unauthenticated calls get 401 and never touch the tick; `set_tick` returns 501 instead of crashing. Tick mechanics unchanged. | APPROVED |
| **S2** | F-11: `GET/POST /users` unauthenticated; two dead `minecraft_uuid` routes | Admin-only `/users` JSON routes; remove the two dead member routes | APPROVED |
| **S3** | F-23: routed `MovesController#create` with a live `byebug` | Remove the route and action; move the `byebug` gem to `:development, :test`; leave `.byebug_history` untouched | APPROVED |

## Release decisions (M08/M09), owner answers 2026-11-16

| ID | Decision | Status |
|---|---|---|
| **R1** | GO: deploy RC `3d7e1dc` to Heroku `star-trader` (v179) using the maintenance sequence. No staging app exists; alternative qualification is the green merged suite, migration rehearsals and race tests. | APPROVED |
| **R2** | Backup verification by `pg:backups:capture` plus Heroku Completed status (no download of production data) | APPROVED |
| **R3** | Production smoke is read-only only (no test identity, no status/Jump writes) | APPROVED |
| **R4** | Proceed despite the pre-existing prod RabbitMQ outage (no prod deliveries since 2026-11-05 15:14 UTC); treat it as a baseline, not a rollback trigger; owner follow-up | APPROVED |

## Closeout decisions (M10), owner answers 2026-11-16

| ID | Decision | Status |
|---|---|---|
| **C1** | Land the closeout evidence on `main` as a **documented docs-only exception**: GitHub/local `main` advance to documentation-only commit(s) after the deployed `3d7e1dc`, whose runtime tree is identical (verified `git diff --name-only 3d7e1dc <closeout>` lists only `docs/`). **No redeploy**; production stays v179 `3d7e1dc`. | APPROVED |
| **C2** | Do not create a physical main checkout. The `main` branch reference equals GitHub `main`; the canonical checkout `/home/dusti/startrader` stays on `codex/restore-bare-jump` with the owner's uncommitted `config/initializers/cors.rb` change and untracked files untouched. | APPROVED |

## Post-release amendments

| ID | Decision | Status |
|---|---|---|
| **Q1-A** | Narrow Q1's player clause. The in-flight freeze follows **the ship named in the status report**, not every ship the player owns: while that ship is flying the server's record wins, but a ship flying or parked elsewhere no longer pins the player. A **paused** journey on any of the player's ships still freezes them, so an interdicted pilot cannot step out of the hold by reporting a status for a different ship, and because a pause never ends on its own. The 40-tick stale-origin guard is unchanged and still considers every ship the player owns. | APPROVED 2026-12-04 |

**Why.** Nothing tells the server a ship was sold in the game: a status report
carries one `ship_guid`, never an inventory, so a sold ship keeps its `user_ships`
row and its journey. Under the all-ships rule that phantom journey froze its
owner for as long as it ran, and their remaining ships came back
`location_mismatch` and were unusable.

Observed 2026-12-04 for `its_aelfwald`: Hull A was sold in the game but kept an
unfinished journey (travel 5476, Pyro Gateway → Terra Gateway, resumed through
the unaudited `resume_by_guid` at 15:44:59, which restarted its clock). The bot
reported the player at Lorville with Hull B and the server answered
`{"status":"ignored","code":"stale_location","reason":"in_flight","ignored_for":["player"]}`,
holding the player at Pyro Gateway. The phantom ship was removed by operator
action (`event=operator_user_ship_removed`, backup `b008` taken first), which
also destroyed its 64 SCU of Iron; the owner chose that over a refund or a
transfer.

**Still open, not addressed by this amendment.** The bot has no call to
`POST /api/user_ships/:guid/destroy` on a sale, so phantom ships keep
accumulating. A sold ship whose journey is *interdicted* still freezes its owner
indefinitely, since the paused case is deliberately retained here.

| ID | Decision | Status |
|---|---|---|
| **Q1-B** | Release Q1's player clause entirely for **in-flight** journeys: the pilot owns their own position, and no unfinished journey on any ship — including the one named in the report — holds the player any more. A **paused** journey still holds them (Q1-A's anti-escape rule survives untouched). Coupled change, required for safety: `ShipTravelArrivalProcessor` lands **only the ship** when the player's `location_source` is `client_status`, i.e. they reported a position of their own after departure; and `LocationSync.player!` now force-stamps the markers on `travel_departure`, so every leg overwrites an earlier `client_status` even when the pilot is already standing at the origin. The ship's in-flight freeze and the 40-tick stale-origin guard are unchanged. | APPROVED 2026-12-07 |

**Why.** Q1-A fixed the case where the frozen player's journey belonged to a
*different* ship, but the server still cannot know where a person is while their
own ship flies. They can die and respawn anywhere, eject, log out, or ride with
someone else. Only the client knows, and the client reports it on every status.

Observed 2026-12-07 for `XxBurntxToastxX`: they died in combat and respawned at
Lorville while Ironclad 804 was genuinely in flight (travel 5549, Samson & Son's
→ Nyx Gateway, departure 878319, arrival 878389). Because the journey was on the
very ship the status named, Q1-A did not apply and the report was answered
`ignored_for: ["player"]`, pinning them to the departure point of a journey they
were no longer aboard. Compare `its_aelfwald` (2026-12-04, Q1-A), the same
symptom reached by selling the hull instead of dying on it.

**Why arrival had to change with it.** Dropping the hold alone would let a
journey finish and drag the player to a destination they never travelled to, the
moment they moved away mid-flight. `travel_arrival` now reads
`location_source`: `client_status` means the pilot spoke for themselves during
this leg, so only the hull lands. Every other source still lands both, which
keeps what the old "player still at origin" condition was removed for losing —
a divergence policy did not create must not leave the player behind. The
force-stamp on departure is what makes `client_status` unambiguous: without it a
report from before the journey would look like one made during it.

**Still open, not addressed by this amendment.** A pilot who dies while
*interdicted* is still stranded at the paused journey's origin, by design:
releasing that hold would also let an interdicted player report their way out of
it. The two needs conflict and the owner has not chosen between them.
