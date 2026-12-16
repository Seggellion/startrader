require "test_helper"

class TickWatchdogJobTest < ActiveSupport::TestCase
  setup do
    @old_queue_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :delayed_job

    Delayed::Job.delete_all
    TickControl.delete_all
    ActiveRecord::Base.connection.execute("DELETE FROM ticks")

    MarketPriceUpdater.stub(:update_prices!, nil) do
      Tick.create!(current_tick: 10, sequence: 1)
    end
  end

  teardown do
    Delayed::Job.delete_all
    TickControl.delete_all
    ActiveJob::Base.queue_adapter = @old_queue_adapter
  end

  test "enqueues a tick job when running and none exists" do
    TickControl.instance.update!(running: true)

    TickWatchdogJob.perform_now

    assert_equal 1, TickJob.pending_count
    assert_equal 1, TickWatchdogJob.pending_count
  end

  test "does nothing except cleanup when disabled" do
    TickControl.instance.update!(running: false)
    TickJob.perform_later

    TickWatchdogJob.perform_now

    assert_equal 0, TickJob.pending_count
    assert_equal 0, TickWatchdogJob.pending_count
  end

  test "stale heartbeat causes recovery even when a future tick exists" do
    control = TickControl.instance
    control.update!(running: true, last_heartbeat_at: 1.hour.ago)
    TickJob.set(wait: 1.hour).perform_later

    TickWatchdogJob.perform_now

    assert_equal 2, TickJob.pending_count
    assert control.reload.last_recovered_at.present?
  end

  # Production, 2026-12-16: the tick job was runnable for hours but the worker
  # never reached it, and the watchdog logged "healthy".
  test "a starved tick is reported, not called healthy or duplicated" do
    control = TickControl.instance
    control.update!(running: true, last_heartbeat_at: 10.minutes.ago)
    TickJob.set(wait_until: 5.minutes.ago).perform_later
    log = StringIO.new
    previous_logger = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log)

    TickWatchdogJob.perform_now

    assert_match(/event="tick_watchdog_starved"/, log.string)
    assert_match(/tick_job_overdue_seconds=30\d/, log.string)
    refute_match(/tick_watchdog_healthy/, log.string)
    assert_equal 1, TickJob.pending_count
    assert_nil control.reload.last_recovered_at
  ensure
    Rails.logger = previous_logger if previous_logger
  end

  test "health reports the worker queue the tick is waiting in" do
    TickControl.instance.update!(running: true)
    TickJob.set(wait_until: 3.minutes.ago).perform_later
    TravelArrivalDispatchJob.set(wait_until: 1.hour.ago).perform_later

    health = TickControl.instance.health

    assert_in_delta 180, health[:tick_job_overdue_seconds], 2
    assert_equal 2, health[:ready_jobs]
    assert_in_delta 3600, health[:oldest_ready_job_wait_seconds], 2
    assert_equal 0, health[:locked_jobs]
  end

  test "watchdog jobs share the tick's queue and priority" do
    TickControl.instance.update!(running: true)
    TickWatchdogJob.ensure_scheduled!

    job = TickWatchdogJob.job_scope.sole
    assert_equal "tick", job.queue
    assert_equal TickJob::PRIORITY, job.priority
  end
end
