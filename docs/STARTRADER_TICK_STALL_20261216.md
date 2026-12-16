# Tick stall, 2026-12-16

## Summary

The production tick stopped advancing at **10:59:43 UTC** on 2026-12-16 (tick 896666) and was still stopped at 15:31 UTC. `tick_controls.running` was true and both dynos were up. The worker was not dead. It was fully occupied retrying arrival notifications to the **prod RabbitMQ broker (`72.167.34.70:5672`)**, which has refused connections since about **2026-11-05**. The tick job was runnable the whole time but sat at the back of the Delayed Job queue.

The suggested cause, too many requests from multiple shards, is not supported by the evidence. Web traffic was light, about 60 requests a minute and mostly assets. The only slow requests were long-lived `/cable` websockets. Shards did contribute indirectly: arrivals on shards wired to the prod broker (`maidenariana`, `ac3nigthmare`, `daddydavetv`) each left one more undeliverable event behind. It was the count of those events, not request volume, that tipped the worker over.

## Evidence (read-only, 2026-12-16 15:31 UTC)

| Source | Finding |
|---|---|
| `tick_controls` | `running = t`, `last_tick_completed_at 10:59:43`, `failure_count 0`, no error. The tick did not fail. It stopped being run. |
| `delayed_jobs` | 670 `TravelArrivalDispatchJob` rows, due from 10:00:23 onward, created at exactly 120 per hour. One `TickJob` due 15:28:02, unlocked, never reserved. |
| `travel_arrival_events` | 11 undelivered events, all `prod`, all `RabbitmqConnection::UnavailableError`, with up to **12,203 attempts**. The last successful prod delivery was 2026-11-05 15:14. All 591 dev events were delivered. |
| Worker log | Each attempt logs `Bunny::ClientTimeout` after **30 s**. Each dispatch job attempts 2 events, takes 60 s, and enqueues 2 more jobs. |
| `pg_stat_activity` | The worker holds a connection `idle in transaction` with row locks on `travel_arrival_events`, waiting on the broker publish. |
| TCP probe from outside Heroku | `72.167.34.70:5672` times out, so the broker is down or firewalled for everyone, not just Heroku. |
| Add-ons | No Heroku Scheduler, so the documented `rake tick:ensure` out-of-band check never runs. |

## How it failed

1. **A slow failure, retried per event.** Every pending prod event was retried about every 256 s, and each retry blocked the only worker for Bunny's default 30 s connect timeout. With N stuck events, the worker spends N × 30 / 256 of its time on them. At 8 events that is 94%. The three new prod events on 2026-12-16 (02:33, 02:59, 05:17) took it past 100%.
2. **Retries multiplied jobs.** Every failed delivery enqueued a new `TravelArrivalDispatchJob` (`after_update_commit :schedule_retry`), with no check for one already queued. Past 100% load, the queue grew without bound.
3. **The tick had no priority.** Delayed Job runs the lowest priority number first, then the oldest `run_at`. Every job had priority 0, so a `TickJob` due "now" waited behind every older dispatch job. With the queue growing faster than it drained, it never reached the front.
4. **The tick also published inline.** `Tick.increment!` → `ShipArrivalJob` → `TravelArrivalDispatchJob.perform_now`, so each tick waited on the broker too. The last tick took 60 s, two timeouts' worth.
5. **The watchdog could not see it.** With a stale heartbeat but a *ready* tick job, it logged `tick_watchdog_healthy`. It also runs in the same starved queue.

## The fix

| Layer | Change |
|---|---|
| Tick isolation | `TickJob` and `TickWatchdogJob` run on queue `tick` at priority `-10`. A due tick waits for at most the job in hand, never the backlog. The separate queue also allows a dedicated tick worker later (`QUEUES=tick`) with no code change. |
| Bounded jobs | `Delayed::Worker.max_run_time` is 15 min (it was 4 h), configurable with `DELAYED_JOB_MAX_RUN_TIME_SECONDS`. |
| Fast failure | RabbitMQ connects give up after 5 s (it was 30 s), configurable with `RABBITMQ_CONNECTION_TIMEOUT`. This also shortens boot, which tries both brokers. |
| Per-broker circuit breaker | When a sweep finds a broker unavailable, it stops trying that broker and holds all of its pending events until the failed event's next retry. Held events keep their attempt count. An outage now costs one 5 s probe per retry window instead of one 30 s attempt per event. Other brokers are unaffected. |
| Time budget | One dispatch sweep runs for at most 20 s, then queues a follow-up for the rest. |
| No job multiplication | `TravelArrivalDispatchJob.ensure_enqueued!` queues a sweep only when no waiting sweep already covers that time. Arrivals, retries and ticks all go through it. |
| Tick off the broker path | `ShipArrivalJob` queues the sweep instead of publishing inline. Arrivals are still recorded in the tick. Only the notification moves to the queue, and it runs right after the tick. |
| Visibility | The watchdog logs `tick_watchdog_starved` (with overdue seconds and queue depth) instead of "healthy". `rake tick:health` now prints `tick_job_overdue_seconds`, `ready_jobs`, `oldest_ready_job_wait_seconds`, `locked_jobs` and `oldest_lock_seconds`. |

Steady-state worker cost of a dead broker: before, about 30 s × N events every 256 s (129% at N = 11). After, about 5 s every 256 s (2%), whatever N is.

Tests: `test/jobs/travel_arrival_dispatch_job_test.rb`, and new cases in `tick_job_test.rb` and `tick_watchdog_job_test.rb`, reproduce each step above. 11 of the 12 new tests fail on the previous code. The 12th, held events being delivered once the broker is back, passes on both. The full suite passes (700 runs).

## After deploying

- The 670 queued dispatch jobs drain on their own. The first one probes the broker once and holds the prod events. The rest find nothing due and finish in milliseconds. The `TickJob` queued by the old code (priority 0) runs once they have drained, and the chain continues at the new priority.
- Check with `heroku run rake tick:health -a star-trader`: `tick_job_overdue_seconds` should be blank or small, `last_tick_completed_at` should advance, and `ready_jobs` should fall toward 0.

## Still open (outside this change)

- **The prod broker itself.** `72.167.34.70:5672` has been unreachable for six weeks. Until it is restored or reconfigured (`rabbitmq_host` setting / `RABBITMQ_HOST`), prod-shard arrival notifications are not delivered. When it returns, the 11 held events, the oldest from 2026-11-05, will be delivered. Decide whether messages that old should still reach the bot.
- **Out-of-band watchdog.** The README recommends Heroku Scheduler running `rake tick:ensure`, but the add-on is not provisioned. Adding it, or an external uptime check on tick health, would catch a stopped worker dyno, which nothing inside the worker can.
- `POST /send_check_status` still publishes to the prod broker inside the web request. It now fails in 5 s instead of 30 s, but still returns an error while the broker is down.
