# One worker dyno runs every Delayed Job, the tick chain included. A job that
# hangs therefore holds up everything queued behind it. Delayed Job's default
# limit is four hours; bound it so that a stuck job is interrupted and the
# worker moves on. Normal jobs finish in seconds.
#
# The same value also decides when a job left locked by a dead worker becomes
# available again.
Delayed::Worker.max_run_time = Integer(
  ENV.fetch("DELAYED_JOB_MAX_RUN_TIME_SECONDS", 15.minutes.to_i), exception: false
).then { |seconds| seconds&.positive? ? seconds : 15.minutes.to_i }.seconds
