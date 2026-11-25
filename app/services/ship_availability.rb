class ShipAvailability
  # Machine-readable counterparts to the human `reason` string (2026-11-25).
  # An interdicted ship was previously only distinguishable by parsing prose,
  # so a client could not tell "still flying" from "stopped and needs a resume".
  # Clients branch on these codes; the prose stays per-endpoint and unchanged.
  CODE_INTERDICTED             = 'interdicted'.freeze
  CODE_IN_TRANSIT              = 'in_transit'.freeze
  CODE_PLAYER_LOCATION_UNKNOWN = 'player_location_unknown'.freeze
  CODE_SHIP_LOCATION_UNKNOWN   = 'ship_location_unknown'.freeze
  CODE_LOCATION_MISMATCH       = 'location_mismatch'.freeze

  # The only supported resolution for an interdiction is an explicit resume
  # (POST /api/user_ships/:guid/resume, or the audited admin flow). Nothing
  # resumes on its own: the tick loop never clears a pause, and a paused
  # journey is excluded from lazy arrival, so a client that does not act on
  # this leaves the player stopped indefinitely.
  ACTION_RESUME_INTERDICTION = 'resume_interdiction'.freeze

  Result = Struct.new(:available, :reason, :player_location, :ship_location, :in_transit,
    :reason_code, :interdicted, :required_action, keyword_init: true)

  # Derives the code in one place so the status and travel reason builders,
  # which keep their own wording, cannot drift apart on meaning again. The
  # branch order must match the caller's reason branches.
  def self.unavailable_code(in_transit:, interdicted:, player_location:, ship_location:)
    return CODE_INTERDICTED if interdicted
    return CODE_IN_TRANSIT if in_transit
    return CODE_PLAYER_LOCATION_UNKNOWN if player_location.nil?
    return CODE_SHIP_LOCATION_UNKNOWN if ship_location.nil?
    return CODE_LOCATION_MISMATCH if ship_location.id != player_location.id

    nil
  end

  def self.required_action_for(code)
    code == CODE_INTERDICTED ? ACTION_RESUME_INTERDICTION : nil
  end

  def initialize(shard_user:, user_ship:, current_tick: Tick.current)
    @shard_user = shard_user
    @user_ship = user_ship
    @current_tick = current_tick
  end

  def status
    process_due_arrival!
    user_ship.reload
    shard_user&.reload

    player_location = ensure_player_location_from_ship
    ship_location = user_ship.location || Location.find_by(name: user_ship.location_name)
    unfinished = unfinished_travel
    in_transit = unfinished.present?
    interdicted = in_transit && unfinished.is_paused?

    reason =
      if interdicted
        "Ship is interdicted. Resolve the existing interdiction and resume its journey before departing."
      elsif in_transit
        "Ship is already in transit."
      elsif player_location.nil?
        "Player location is unknown; initialize current location  with *status before use."
      elsif ship_location.nil?
        "Ship location is unknown; initialize the ship with *status before use."
      elsif ship_location.id != player_location.id
        "Ship is at #{ship_location.name}, but player is at #{player_location.name}."
      end

    code = self.class.unavailable_code(in_transit: in_transit, interdicted: interdicted,
      player_location: player_location, ship_location: ship_location)

    Result.new(
      available: reason.nil?,
      reason: reason,
      player_location: player_location,
      ship_location: ship_location,
      in_transit: in_transit,
      reason_code: code,
      interdicted: interdicted,
      required_action: self.class.required_action_for(code)
    )
  end

  def validate_usable!
    result = status
    unless result.available
      TravelLifecycle.assert_free!(user_ship,current_tick) if result.in_transit
      raise TravelLifecycle::Error.new('location_mismatch',result.reason)
    end

    result
  end

  # "Unfinished" includes a paused journey, so this stays true for an
  # interdicted ship. Callers that need to tell the two apart read
  # Result#interdicted or #reason_code.
  def in_transit?
    unfinished_travel.present?
  end

  # The ship's single unfinished journey, if any. Read rather than counted so
  # the caller can tell an active journey from a paused (interdicted) one; the
  # unique index index_one_unfinished_journey_per_ship keeps this to one row.
  def unfinished_travel
    user_ship.ship_travels
             .where(completed_at_tick: nil)
             .order(updated_at: :desc)
             .first
  end

  def process_due_arrival!
    travel = user_ship.ship_travels
                      .where(is_paused: false, completed_at_tick: nil)
                      .where.not(arrival_tick: 0)
                      .where("arrival_tick <= ?", current_tick)
                      .order(arrival_tick: :desc, updated_at: :desc)
                      .first

    ShipTravelArrivalProcessor.new(travel: travel, current_tick: current_tick).call if travel
  rescue StandardError => error
    Rails.logger.error("event=lazy_arrival_failed ship_id=#{user_ship.id} error_class=#{error.class.name}")
    raise TravelLifecycle::Error.new('internal_failure','Arrival could not complete; the journey is retained for retry.')
  end

  private

  attr_reader :shard_user, :user_ship, :current_tick

  def ensure_player_location_from_ship
    return unless shard_user
    player_location = shard_user.current_location
    return player_location if player_location

    ship_location = user_ship.location || Location.find_by(name: user_ship.location_name)
    return unless ship_location

    LocationSync.player!(shard_user, ship_location, source: 'repair')
    ship_location
  end
end
