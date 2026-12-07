require 'test_helper'
require_relative '../support/travel_repair_fixtures'

class StatusLocationSyncTest < ActiveSupport::TestCase
  include TravelRepairFixtures
  setup { setup_travel_repair }

  def report(location, **extra)
    TradeService.status(ship_guid: @hull.guid, ship_model: @catalog_ship.model,
      shard_uuid: @shard.channel_uuid, player_guid: @user.uid, player_name: @user.username,
      location: location, **extra)
  end

  def complete_gate
    travel = gate_start
    ShipTravelArrivalProcessor.new(travel: travel, current_tick: travel.arrival_tick).call
    travel
  end

  # Q1 stale-origin guard: within the window, a report naming the completed
  # journey's origin cannot undo the arrival.
  test 'stale status cannot undo a completed gate arrival or alter durable completion' do
    complete_gate
    before = [location_state, assets, TravelRequestReceipt.sole.attributes, TravelArrivalEvent.sole.attributes]
    response = report(@gate.name)
    assert_equal @destination.name, response.dig(:ship, :location)
    assert_equal @destination.name, response[:player_location]
    assert_equal 'stale_location', response.dig(:location_sync, :code)
    assert_equal 'recent_origin', response.dig(:location_sync, :reason)
    assert_equal %w[ship player], response.dig(:location_sync, :ignored_for)
    assert_equal before, [location_state, assets, TravelRequestReceipt.sole.attributes, TravelArrivalEvent.sole.attributes]
  end

  test 'matching report confirms canonical locations without changing response shape' do
    complete_gate
    before = location_state
    response = report(@destination.name)
    assert_equal 'success', response[:status]
    refute response.key?(:location_sync)
    assert_equal before, location_state
  end

  test 'ordinary completion is protected even after journey cleanup and without an outbox' do
    travel = saved_trip
    ShipTravelArrivalProcessor.new(travel: travel, current_tick: 100, notify: false).call
    assert_empty ShipTravel.all
    assert_empty TravelArrivalEvent.all
    response = report(@origin.name)
    assert_equal @destination.name, response[:player_location]
    assert_equal @destination.name, @hull.reload.location_name
    assert_equal 'completed', TravelRequestReceipt.sole.outcome
  end

  test 'legacy status cannot undo a completed jump' do
    complete_gate
    before = location_state
    response = TradeService.status(username: @user.username, shard: @shard.channel_uuid, location: @gate.name)
    assert_equal @destination.name, response[:player_location]
    assert_equal @destination.name, response.dig(:ship, :location)
    assert_equal 'ignored', response.dig(:location_sync, :status)
    assert_equal before, location_state
  end

  test 'location free status leaves completed state unchanged' do
    complete_gate
    before = location_state
    response = report(nil)
    assert_equal @destination.name, response[:player_location]
    refute response.key?(:location_sync)
    assert_equal before, location_state
    TradeService.status(username: @user.username, shard: @shard.channel_uuid)
    assert_equal before, location_state
  end

  test 'a fresh return journey remains possible after rejecting stale status' do
    complete_gate
    report(@gate.name)
    returning = GateTravelService.new(ship_guid: @hull.guid, travel_guid: 'guarded-return', gateway_name: 'Repair A Gateway').call
    assert_equal @destination, returning.origin_location
    assert_equal @gate, returning.arrival_location
    ShipTravelArrivalProcessor.new(travel: returning.travel, current_tick: returning.travel.arrival_tick).call
    assert_equal @gate.name, @hull.reload.location_name
    assert_equal @gate.name, @player.reload.current_location_name
    assert_equal 2, TravelRequestReceipt.where(outcome: 'completed').count
  end

  test 'pre-travel status initialization and existing external relocation remain supported' do
    response = report(@destination.name)
    assert_equal @destination.name, @hull.reload.location_name
    assert_equal @destination.name, @player.reload.current_location_name
    refute response.key?(:location_sync)
    assert_empty TravelRequestReceipt.all
  end

  # Q1 (N-01): v173's permanent protection is narrowed. Wall-clock age does not
  # matter; the guard is measured in game ticks after completion.
  test 'stale-origin guard ignores receipt age but expires after the tick window' do
    travel = complete_gate
    TravelRequestReceipt.sole.update_columns(created_at: 2.years.ago, updated_at: 2.years.ago)
    report(@gate.name)
    assert_equal @destination.name, @hull.reload.location_name
    assert_equal @destination.name, @player.reload.current_location_name

    Tick.instance.update_columns(current_tick: travel.arrival_tick + StatusLocationSync::STALE_ORIGIN_WINDOW_TICKS + 1)
    response = report(@gate.name)
    refute response.key?(:location_sync)
    assert_equal @gate.name, @hull.reload.location_name
    assert_equal @gate.name, @player.reload.current_location_name
    assert_equal 'client_status', @player.location_source
  end

  test 'idle status after a completed journey updates locations again (N-01)' do
    complete_gate
    response = report(@origin.name)
    refute response.key?(:location_sync)
    assert_equal @origin.name, @hull.reload.location_name
    assert_equal @origin.name, @player.reload.current_location_name
    assert_equal 'client_status', @player.location_source
    assert_not_nil @player.location_updated_at
  end

  test 'historical valid interdiction and mismatched player stay byte for byte unchanged' do
    travel = saved_trip
    travel.interdict!(95)
    @player.update_current_location!(@destination)
    before = [travel.reload.attributes, @hull.reload.attributes, @player.reload.attributes, assets]
    response = report(@origin.name)
    assert_equal before, [travel.reload.attributes, @hull.reload.attributes, @player.reload.attributes, assets]
    assert_equal 'interdicted', response.dig(:ship, :travel_state)
    assert_equal 0, travel.arrival_tick
    assert_equal ['player'], response.dig(:location_sync, :ignored_for)
    assert_empty TravelRequestReceipt.all
  end

  test 'status for another ship cannot relocate the player of a paused journey' do
    travel = saved_trip
    travel.interdict!(95)
    other = UserShip.create!(user: @user, ship: @catalog_ship, shard: @shard, shard_user: @player,
      guid: 'another-hull', location_name: @origin.name, total_scu: 20, used_scu: 0)
    before = [travel.reload.attributes, @hull.reload.attributes, @player.reload.attributes]
    response = TradeService.status(ship_guid: other.guid, ship_model: @catalog_ship.model,
      shard_uuid: @shard.channel_uuid, player_guid: @user.uid, player_name: @user.username, location: @destination.name)
    assert_equal before, [travel.reload.attributes, @hull.reload.attributes, @player.reload.attributes]
    assert_equal @destination.name, other.reload.location_name
    assert_equal @origin.name, response[:player_location]
    assert_equal ['player'], response.dig(:location_sync, :ignored_for)
  end

  # Q1 narrowed 2026-12-04. An ORDINARY journey on one ship no longer pins the
  # player, so a ship sold in the game cannot make its owner's remaining ships
  # unusable with its leftover journey. The paused case above is deliberately
  # unchanged: a pause holds the pilot, an ordinary flight holds only that hull.
  test 'status for another ship relocates the player while an ordinary journey runs elsewhere' do
    travel = saved_trip
    other = UserShip.create!(user: @user, ship: @catalog_ship, shard: @shard, shard_user: @player,
      guid: 'ordinary-other-hull', location_name: @origin.name, total_scu: 20, used_scu: 0)
    travel_before = travel.reload.attributes
    hull_before = @hull.reload.attributes

    response = TradeService.status(ship_guid: other.guid, ship_model: @catalog_ship.model,
      shard_uuid: @shard.channel_uuid, player_guid: @user.uid, player_name: @user.username,
      location: @destination.name)

    # The player follows the report, and so does the ship it was about.
    assert_equal @destination.name, response[:player_location]
    assert_equal @destination.name, @player.reload.current_location_name
    assert_equal @destination.name, other.reload.location_name
    assert_nil response.dig(:location_sync, :ignored_for)

    # The flying ship and its journey are still server-authoritative.
    assert_equal travel_before, travel.reload.attributes
    assert_equal hull_before, @hull.reload.attributes
  end

  # The stale value is now the jump's actual origin (the gateway): under Q2 the
  # fixture walks to the gate, so the station is not a journey origin.
  test 'new ship initialization cannot bypass the saved player location' do
    complete_gate
    before = location_state
    response = TradeService.status(ship_guid: 'fresh-hull', ship_model: @catalog_ship.model,
      shard_uuid: @shard.channel_uuid, player_guid: @user.uid, player_name: @user.username, location: @gate.name)
    assert_equal before, location_state
    assert_equal @gate.name, response.dig(:ship, :location)
    assert_equal @destination.name, response[:player_location]
    assert_equal ['player'], response.dig(:location_sync, :ignored_for)
  end

  test 'status cannot reassign travel managed ship identity to evade location protection' do
    complete_gate
    # Q3: the target shard must be registered, so the identity guard is what refuses.
    Shard.create!(name: 'Unrelated Shard', region: 'us', channel_uuid: 'unrelated-shard')
    before = [@hull.reload.attributes, @player.reload.attributes,
      User.count, Shard.count, ShardUser.count, Ship.count]
    error = assert_raises(TravelLifecycle::Error) do
      TradeService.status(ship_guid: @hull.guid, ship_model: 'Unrelated model',
        shard_uuid: 'unrelated-shard', player_guid: 'unrelated-user', player_name: 'Unrelated pilot',
        location: @origin.name)
    end
    assert_equal 'status_identity_conflict', error.code
    assert_equal before, [@hull.reload.attributes, @player.reload.attributes,
      User.count, Shard.count, ShardUser.count, Ship.count]
  end

  # Q1-B 2026-12-07: an unfinished journey still protects the SHIP, but no
  # longer the pilot. The person can be anywhere — dead and respawned, most of
  # all — so their own report is taken, while the hull and the journey are
  # untouched. ShipTravelArrivalProcessor then lands only the ship.
  test 'pending ordinary journey holds the ship but no longer the pilot' do
    travel = saved_trip
    travel_before = travel.attributes
    hull_before = @hull.reload.attributes

    response = report(@destination.name)

    assert_equal travel_before, travel.reload.attributes
    assert_equal hull_before, @hull.reload.attributes
    assert_equal @destination.name, @player.reload.current_location_name
    assert_equal 'client_status', @player.location_source
    assert_equal ['ship'], response.dig(:location_sync, :ignored_for)
  end

  test 'canonical wallet updates remain independent of a rejected location report' do
    complete_gate
    response = report(@gate.name, wallet_balance: 12_345)
    assert_equal 12_345, response[:wallet_balance]
    assert_equal 12_345, @player.reload.wallet_balance
    assert_equal @destination.name, @player.current_location_name
    assert_equal @destination.name, @hull.reload.location_name
  end
end
