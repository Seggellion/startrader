class TravelArrivalDispatchJob < ApplicationJob
  queue_as :travel_notifications

  BATCH_SIZE = 100
  # Wall-clock budget for one sweep. Events it does not reach are left to a
  # follow-up sweep, so one dispatch job never holds the shared worker for
  # long, whatever the brokers are doing.
  TIME_BUDGET = 20.seconds

  # Bounded sweep of every committed, undelivered event that is due. Each tick
  # makes sure one is queued (ShipArrivalJob), so events are found even when
  # an enqueue callback was lost.
  #
  # When a broker cannot be reached, the sweep stops trying it: the first
  # failure defers every pending event for that broker until the failed
  # event's next retry, so an outage costs one connection attempt per retry
  # window instead of one per event per sweep (production, 2026-12-16).
  def perform
    deadline = monotonic_now + self.class.time_budget
    unavailable_environments = []

    due_event_ids.each do |id|
      if monotonic_now >= deadline
        self.class.ensure_enqueued!
        Rails.logger.warn("event=arrival_dispatch_budget_exhausted next_event_id=#{id}")
        break
      end

      event = TravelArrivalEvent.find_by(id: id)
      next unless event
      next if unavailable_environments.include?(event.rabbitmq_environment)

      begin
        outcome = event.deliver!
      rescue StandardError => error
        Rails.logger.error("event=arrival_dispatch_failed event_id=#{id} error_class=#{error.class.name}")
        next
      end

      next unless outcome == :broker_unavailable

      unavailable_environments << event.rabbitmq_environment
      defer_broker(event.reload)
    end
  end

  # Queues one sweep to run at `at` (default now) unless a waiting sweep
  # already covers it. Every arrival, retry and tick asks for a sweep; without
  # this check each failed delivery added a job, and an unreachable broker grew
  # the queue faster than the worker could drain it.
  def self.ensure_enqueued!(at: nil)
    at ||= Time.current
    return :already_enqueued if delayed_job_adapter? && waiting_jobs.where("run_at <= ?", at).exists?

    set(wait_until: at).perform_later
    :enqueued
  end

  def self.time_budget = TIME_BUDGET

  # Sweeps queued and not yet started. A sweep that is running has already
  # chosen its events, so it does not count.
  def self.waiting_jobs
    Delayed::Job.where(queue: queue_name, failed_at: nil, locked_at: nil)
                .where("handler LIKE ?", "%job_class: #{name}%")
  end

  def self.delayed_job_adapter?
    queue_adapter.is_a?(ActiveJob::QueueAdapters::DelayedJobAdapter)
  end

  private

  def due_event_ids
    TravelArrivalEvent.pending
                      .where("next_attempt_at IS NULL OR next_attempt_at <= ?", Time.current)
                      .order(:id).limit(BATCH_SIZE).pluck(:id)
  end

  def defer_broker(event)
    retry_at = event.next_attempt_at || Time.current
    deferred = TravelArrivalEvent.defer_environment!(event.rabbitmq_environment, retry_at)
    Rails.logger.warn(
      "event=arrival_broker_unavailable environment=#{event.rabbitmq_environment.inspect} " \
        "probe_event_id=#{event.id} deferred_events=#{deferred} retry_at=#{retry_at.utc.iso8601}"
    )
  end

  def monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
