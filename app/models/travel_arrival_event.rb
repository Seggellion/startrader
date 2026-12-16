class TravelArrivalEvent < ApplicationRecord
  after_create_commit :schedule_delivery
  after_update_commit :schedule_retry, if: -> { saved_change_to_attempts? && sent_at.nil? }
  scope :pending, -> { where(sent_at:nil) }

  def schedule_delivery
    TravelArrivalDispatchJob.ensure_enqueued!
  rescue StandardError => error
    # Tick sweep independently discovers committed events if enqueue is lost.
    Rails.logger.error("event=arrival_enqueue_failed event_id=#{id} error_class=#{error.class.name}")
  end

  def schedule_retry
    TravelArrivalDispatchJob.ensure_enqueued!(at:next_attempt_at)
  rescue StandardError => error
    Rails.logger.error("event=arrival_retry_enqueue_failed event_id=#{id} error_class=#{error.class.name}")
  end

  # Holds every pending event for one broker until `retry_at` without counting
  # an attempt. update_all skips the retry callback on purpose: the caller
  # needs one sweep at retry_at, not one job per event. Returns the row count.
  def self.defer_environment!(environment,retry_at)
    pending.where(rabbitmq_environment:environment)
      .where('next_attempt_at IS NULL OR next_attempt_at < ?',retry_at)
      .update_all(next_attempt_at:retry_at,updated_at:Time.current)
  end

  # Returns :sent, :failed (this message), :broker_unavailable (the whole
  # broker), or nil when another dispatcher holds the event or it is not due.
  def deliver!
    # A transaction-scoped row lock is a crash-recoverable claim: process death
    # releases it. SKIP LOCKED lets other dispatchers continue without waiting.
    self.class.transaction do
      event=self.class.where(id:id,sent_at:nil).lock('FOR UPDATE SKIP LOCKED').first
      return unless event
      return if event.next_attempt_at && event.next_attempt_at > Time.current
      begin
        RabbitmqSender.send_arrival_event(event)
        event.update!(sent_at:Time.current,attempts:event.attempts+1,last_error_class:nil)
        trace = "event=arrival_published arrival_event_id=#{event.id} " \
          "attempts=#{event.attempts} rabbitmq=#{event.rabbitmq_environment}"
        ActiveRecord.after_all_transactions_commit { Rails.logger.info(trace) }
        :sent
      rescue StandardError => error
        event.update!(attempts:event.attempts+1,last_error_class:error.class.name,
          next_attempt_at:Time.current+[2**[event.attempts,8].min,300].min.seconds)
        Rails.logger.error("event=arrival_delivery_failed event_id=#{event.id} error_class=#{error.class.name}")
        RabbitmqConnection.broker_unavailable?(error) ? :broker_unavailable : :failed
      end
    end
  end
end
