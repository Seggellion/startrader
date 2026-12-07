require 'test_helper'
require_relative '../support/travel_repair_fixtures'

# M03 — single location writer, instrumentation and delivery guard (F-03, F-20).
class LocationSyncTest < ActionDispatch::IntegrationTest
  include TravelRepairFixtures
  setup { setup_travel_repair }

  test 'player write records source and time only when the location changes' do
    @player.update_columns(location_updated_at: nil, location_source: nil)
    LocationSync.player!(@player, @origin, source: 'repair')
    assert_nil @player.reload.location_source, 'unchanged location must not touch the markers'

    LocationSync.player!(@player, @destination, source: 'client_status')
    @player.reload
    assert_equal @destination.name, @player.current_location_name
    assert_equal 'client_status', @player.location_source
    assert_in_delta Time.current, @player.location_updated_at, 5
  end

  test 'legacy coordinate keys survive a named-location write' do
    @player.update_columns(last_location: { 'name' => @origin.name, 'x' => 1.5, 'y' => -2, 'z' => 3 })
    LocationSync.player!(@player.reload, @destination, source: 'admin')
    payload = @player.reload.last_location
    assert_equal [1.5, -2, 3], payload.values_at('x', 'y', 'z')
    assert_equal @destination.name, payload['name']
    assert_equal @destination.id, payload['id']
  end

  test 'unknown sources are refused' do
    assert_raises(ArgumentError) { LocationSync.player!(@player, @destination, source: 'guess') }
  end

  test 'ship and player change together or not at all' do
    failing = ->(*) { raise ActiveRecord::RecordInvalid.new(@player) }
    @player.stub(:update_current_location!, failing) do
      assert_raises(ActiveRecord::RecordInvalid) do
        LocationSync.both!(ship: @hull, player: @player, location: @destination, source: 'repair')
      end
    end
    assert_equal @origin.name, @hull.reload.location_name
    assert_equal @origin.name, @player.reload.current_location_name
  end

  # Q1-B 2026-12-07: departure records itself even when the player is already
  # standing at the origin and the name does not change. Arrival reads
  # location_source to decide whether the pilot is still aboard, so a
  # client_status left over from before the journey must not survive into it.
  test 'departure stamps its own authority from the co-located origin, and arrival lands both' do
    walk_to_gate!
    walked_at = @player.reload.location_updated_at
    travel = gate_start

    @player.reload
    assert_equal 'travel_departure', @player.location_source
    assert_operator @player.location_updated_at, :>=, walked_at
    assert_equal @gate.name, @player.current_location_name, 'the name itself is unchanged'

    ShipTravelArrivalProcessor.new(travel: travel, current_tick: travel.arrival_tick, notify: false).call
    assert_equal 'travel_arrival', @player.reload.location_source
    assert_equal @destination.name, @player.current_location_name
    assert_equal @destination.name, @hull.reload.location_name
  end

  # The pilot owns their own position, so arrival must not drag someone to a
  # destination they never travelled to. A player who dies and respawns reports
  # it through status mid-flight; only the ship completes the journey.
  test 'arrival lands only the ship when the pilot reported their own position mid-flight' do
    travel = gate_start
    LocationSync.player!(@player.reload, @origin, source: 'client_status')
    assert_equal 'client_status', @player.reload.location_source

    ShipTravelArrivalProcessor.new(travel: travel, current_tick: travel.arrival_tick, notify: false).call

    assert_equal @destination.name, @hull.reload.location_name, 'the ship still arrives'
    assert_equal @origin.name, @player.reload.current_location_name,
      'the pilot stays where they reported being'
    assert_equal 'client_status', @player.location_source
    refute ShipTravel.exists?(travel.id), 'the journey still completes and is cleaned up'
  end

  test 'delivery is refused while a journey is unfinished and never moves the player' do
    travel = gate_start
    before = location_state
    post '/api/ships/deliver_ship', params: { ship_guid: @hull.guid, location: @destination.name, secret_guid: 'repair-secret' }
    assert_equal 'error', response.parsed_body['Status']
    assert_match(/unfinished journey/, response.parsed_body['ErrorText'])
    assert_equal before, location_state
    assert ShipTravel.exists?(travel.id)

    ShipTravelArrivalProcessor.new(travel: travel, current_tick: travel.arrival_tick, notify: false).call
    player_before = @player.reload.current_location_name
    post '/api/ships/deliver_ship', params: { ship_guid: @hull.guid, location: @origin.name, secret_guid: 'repair-secret' }
    assert_equal 'success', response.parsed_body['Status']
    assert_equal @origin.name, @hull.reload.location_name
    assert_equal player_before, @player.reload.current_location_name
  end
end
