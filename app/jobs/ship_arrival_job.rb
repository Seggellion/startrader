class ShipArrivalJob < ApplicationJob
  queue_as :default

  def perform
    current_tick = Tick.current
  
    # Find all ships scheduled to arrive at or before the current tick.
    ShipTravel.where("arrival_tick <= ?", current_tick)
              .where.not(arrival_tick: 0)
              .where(is_paused: false, completed_at_tick: nil)
              .find_each do |travel|
      begin
        ShipTravelArrivalProcessor.new(travel: travel, current_tick: current_tick).call
      rescue StandardError => error
        Rails.logger.error("event=arrival_failed travel_id=#{travel.id} error_class=#{error.class.name}")
      end
    end
    # Queue the broker publish instead of doing it here. This job runs inside
    # the tick, and the tick must not wait on an external broker.
    TravelArrivalDispatchJob.ensure_enqueued!
  end
  
end
