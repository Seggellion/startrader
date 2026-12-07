class ShipTravelArrivalProcessor
  def initialize(travel:, current_tick:Tick.current, notify:true)
    @travel,@current_tick,@notify=travel,current_tick,notify
  end
  def call
    return @travel if @travel.destroyed?
    TravelLifecycle.with_ship(@travel.user_ship) do
      TravelRequestReceipt.lock_guid!(@travel.travel_guid)
      @travel.lock!
      next unless @travel.due_for_arrival?(@current_tick)
      raise TravelLifecycle::Error.new('invalid_state','Travel needs review.') if TravelState.new(@travel,tick:@current_tick).invalid?
      # Multiple unfinished journeys are never resolved by choosing one arbitrarily.
      if @travel.user_ship.ship_travels.where(completed_at_tick:nil).count != 1
        raise TravelLifecycle::Error.new('invalid_state','Duplicate unfinished journeys need review.')
      end
      # M03 / Q1: departure normalizes the ship's player to the origin, so
      # arrival normally lands the ship and its own player together.
      #
      # Q1-B (2026-12-07): unless the pilot has reported a position of their own
      # since this leg began, in which case they are not aboard — they died and
      # respawned, or left the ship — and only the ship arrives. Departure
      # stamps location_source travel_departure for every leg, so client_status
      # here can only have been written during the journey. Any other source
      # still lands the player, which keeps the protection the earlier "player
      # still at origin" condition was removed for losing: a divergence this
      # service did not cause by policy must not leave the player behind.
      if pilot_reported_own_position?
        LocationSync.ship!(@travel.user_ship, @travel.to_location,
          source:'travel_arrival', status:arrival_status)
      else
        LocationSync.both!(ship:@travel.user_ship, player:@travel.user_ship.shard_user,
          location:@travel.to_location, source:'travel_arrival', status:arrival_status)
      end
      TravelRequestReceipt.finish!(@travel,'completed',@current_tick)
      if @notify
        TravelArrivalEvent.create!(event_guid:SecureRandom.uuid,travel_guid:@travel.travel_guid,
          rabbitmq_environment:@travel.rabbitmq_environment,payload:RabbitmqSender.ship_report_payload(@travel))
      end
      receipt_id = TravelRequestReceipt.find_by!(travel_guid:@travel.travel_guid).id
      trace = "event=travel_completed receipt_id=#{receipt_id} user_ship_id=#{@travel.user_ship_id} " \
        "from_location_id=#{@travel.from_location_id} to_location_id=#{@travel.to_location_id} " \
        "completed_at_tick=#{@current_tick} rabbitmq=#{@travel.rabbitmq_environment}"
      @travel.cleanup_after_arrival!(@current_tick)
      ActiveRecord.after_all_transactions_commit { Rails.logger.info(trace) }
    end
    @travel
  rescue ActiveRecord::RecordNotFound
    @travel
  end
  private
  # True when the player's saved location was last written by a client status
  # report. Departure always stamps travel_departure (LocationSync.player!), so
  # this can only mean a report made after the journey started.
  def pilot_reported_own_position?
    @travel.user_ship.shard_user&.location_source == LocationSync::CLIENT
  end

  def arrival_status
    {'space_station'=>'docked','planet'=>'in orbit','moon'=>'in orbit','city'=>'landed','outpost'=>'landed'}
      .fetch(@travel.to_location.classification,'floating')
  end
end
