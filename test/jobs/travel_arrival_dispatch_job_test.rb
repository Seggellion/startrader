require "test_helper"
require_relative "../support/fake_rabbitmq"

# Production, 2026-12-16: the prod broker had been unreachable since
# 2026-11-05. Every sweep tried every pending prod event, each attempt blocked
# the only worker for Bunny's 30 s connect timeout, and every failure queued
# another dispatch job. The queue outgrew the worker and the tick starved.
class TravelArrivalDispatchJobTest < ActiveSupport::TestCase
  setup do
    TravelArrivalEvent.delete_all
    Setting.delete_all
    Setting.create!(key: "rabbitmq_host", value: "prod-host", setting_type: "text")
    Setting.create!(key: "rabbitmq_dev_host", value: "dev-host", setting_type: "text")
    RabbitmqConnection.reset!
    @old_queue_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :delayed_job
  end

  teardown do
    RabbitmqConnection.reset!
    ActiveJob::Base.queue_adapter = @old_queue_adapter
  end

  test "an unreachable broker costs one connection attempt and holds back its other events" do
    prod_events = 3.times.map { create_event("prod") }
    dev_event = create_event("dev")
    connects = []

    FakeRabbitmq.stub_bunny(unreachable: ["prod-host"], connect_log: connects) do
      TravelArrivalDispatchJob.perform_now
    end

    assert_equal 1, connects.count { |options| options[:host] == "prod-host" }
    assert dev_event.reload.sent_at, "a down prod broker must not hold back dev"

    probe, *held = prod_events.map(&:reload)
    assert_equal 1, probe.attempts
    assert_equal "RabbitmqConnection::UnavailableError", probe.last_error_class
    held.each do |event|
      assert_nil event.sent_at
      assert_equal 0, event.attempts, "held events are not counted as attempted"
      assert_equal probe.next_attempt_at, event.next_attempt_at
    end

    # Another sweep inside the retry window leaves the broker alone.
    FakeRabbitmq.stub_bunny(unreachable: ["prod-host"], connect_log: connects) do
      TravelArrivalDispatchJob.perform_now
    end
    assert_equal 1, connects.count { |options| options[:host] == "prod-host" }
  end

  test "held events are delivered once the broker is back" do
    prod_events = 3.times.map { create_event("prod") }
    FakeRabbitmq.stub_bunny(unreachable: ["prod-host"]) { TravelArrivalDispatchJob.perform_now }

    travel_to(prod_events.first.reload.next_attempt_at + 1.second) do
      FakeRabbitmq.stub_bunny { TravelArrivalDispatchJob.perform_now }
    end

    assert prod_events.all? { |event| event.reload.sent_at }
  end

  test "broker connections give up after a short timeout" do
    create_event("prod")
    connects = []

    FakeRabbitmq.stub_bunny(connect_log: connects) { TravelArrivalDispatchJob.perform_now }

    assert_equal RabbitmqConnection::DEFAULT_CONNECTION_TIMEOUT, connects.sole[:connection_timeout]
    assert_operator connects.sole[:connection_timeout], :<, 30
  end

  test "an outage leaves one waiting sweep, not one job per failed delivery" do
    11.times { create_event("prod") }
    Delayed::Job.delete_all

    FakeRabbitmq.stub_bunny(unreachable: ["prod-host"]) { TravelArrivalDispatchJob.perform_now }

    retry_job = TravelArrivalDispatchJob.waiting_jobs.sole
    assert_in_delta TravelArrivalEvent.pending.minimum(:next_attempt_at).to_f, retry_job.run_at.to_f, 0.01

    # The next window: the probe fails again and the queue still holds one sweep.
    travel_to(retry_job.run_at + 1.second) do
      FakeRabbitmq.stub_bunny(unreachable: ["prod-host"]) { TravelArrivalDispatchJob.perform_now }
    end
    assert_equal 1, TravelArrivalDispatchJob.waiting_jobs.count
  end

  test "ensure_enqueued keeps one waiting sweep for any requested time" do
    Delayed::Job.delete_all

    3.times { TravelArrivalDispatchJob.ensure_enqueued! }
    assert_equal :already_enqueued, TravelArrivalDispatchJob.ensure_enqueued!(at: 5.minutes.from_now)
    assert_equal 1, TravelArrivalDispatchJob.waiting_jobs.count

    # A waiting sweep that runs later than requested does not cover the request.
    TravelArrivalDispatchJob.waiting_jobs.update_all(run_at: 10.minutes.from_now)
    assert_equal :enqueued, TravelArrivalDispatchJob.ensure_enqueued!
    assert_equal 2, TravelArrivalDispatchJob.waiting_jobs.count

    # A sweep already running has chosen its events and does not count.
    Delayed::Job.update_all(locked_at: Time.current, locked_by: "test-worker")
    assert_equal :enqueued, TravelArrivalDispatchJob.ensure_enqueued!
    assert_equal 1, TravelArrivalDispatchJob.waiting_jobs.count
  end

  test "a sweep that runs out of time stops and queues a follow-up" do
    event = create_event("prod")
    Delayed::Job.delete_all

    TravelArrivalDispatchJob.stub(:time_budget, 0.seconds) do
      RabbitmqSender.stub(:send_arrival_event, ->(_) { flunk "an exhausted sweep must not publish" }) do
        TravelArrivalDispatchJob.perform_now
      end
    end

    assert_equal 0, event.reload.attempts
    assert_equal 1, TravelArrivalDispatchJob.waiting_jobs.count
  end

  test "the tick queues the broker publish instead of waiting on it" do
    event = create_event("prod")
    Delayed::Job.delete_all

    RabbitmqSender.stub(:send_arrival_event, ->(_) { flunk "the tick must not publish inline" }) do
      ShipArrivalJob.perform_now
    end

    assert_equal 0, event.reload.attempts
    assert_equal 1, TravelArrivalDispatchJob.waiting_jobs.count
  end

  private

  def create_event(environment)
    TravelArrivalEvent.create!(
      event_guid: SecureRandom.uuid,
      travel_guid: SecureRandom.uuid,
      rabbitmq_environment: environment,
      payload: { "routing_key" => "maidenb0tevents.test", "fields" => Array.new(13) { |i| "field-#{i}" } }
    )
  end
end
