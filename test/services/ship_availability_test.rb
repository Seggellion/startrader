require "test_helper"

# Covers the structured unavailability contract (2026-11-25). An interdicted
# ship was previously reported with the same prose and the same shape as a ship
# still flying, so a caller could not tell "wait for arrival" from "this needs
# an explicit resume or it never moves again".
class ShipAvailabilityTest < ActiveSupport::TestCase
  setup do
    ShipTravel.delete_all
    UserShip.delete_all
    ShardUser.delete_all
    User.delete_all
    Ship.delete_all
    Shard.delete_all
    Location.delete_all
    Setting.delete_all
    Setting.create!(key: "seconds_per_tick", value: "5", setting_type: "text")
    Tick.delete_all
    Tick.create!(current_tick: 10, sequence: 1)

    @shard = Shard.create!(name: "AvailabilityShard", region: "us", channel_uuid: "availability-shard")
    @user = User.create!(username: "AvailPilot", twitch_id: "avail-twitch",
      uid: "avail-uid", user_type: "player")
    @shard_user = ShardUser.create!(user: @user, shard_id: @shard.id,
      shard_name: @shard.name, wallet_balance: 1_000)
    @origin = Location.create!(name: "Avail Origin", classification: "city", star_system_name: "Stanton")
    @destination = Location.create!(name: "Avail Destination", classification: "city", star_system_name: "Stanton")
    @ship = Ship.create!(model: "Avail Hauler", slug: "avail-hauler", scu: 4, speed: 100)
    @user_ship = UserShip.create!(user: @user, ship: @ship, shard: @shard, shard_user: @shard_user,
      guid: "avail-ship-guid", ship_slug: @ship.slug, location_name: @origin.name,
      total_scu: @ship.scu, used_scu: 0)
    @shard_user.update_current_location!(@origin, source: "test")
  end

  def availability
    ShipAvailability.new(shard_user: @shard_user.reload, user_ship: @user_ship.reload, current_tick: 10)
  end

  def create_travel!(guid:)
    ShipTravel.create!(user_ship: @user_ship, from_location: @origin, to_location: @destination,
      travel_guid: guid, departure_tick: 5, arrival_tick: 20, total_duration_ticks: 15,
      interdict_window_percent: 15)
  end

  test "an idle co-located ship is available with no code or action" do
    result = availability.status

    assert result.available
    assert_nil result.reason
    assert_nil result.reason_code
    assert_equal false, result.interdicted
    assert_nil result.required_action
  end

  test "an interdicted ship reports the interdicted code and a resume action" do
    create_travel!(guid: "avail-interdicted").interdict!(10)

    result = availability.status

    refute result.available
    assert_equal ShipAvailability::CODE_INTERDICTED, result.reason_code
    assert_equal true, result.interdicted
    assert_equal ShipAvailability::ACTION_RESUME_INTERDICTION, result.required_action
    assert_match(/interdicted/i, result.reason)
    # Still unfinished, so in_transit stays true for backward compatibility.
    assert_equal true, result.in_transit
  end

  test "a moving ship reports in_transit and offers no resume action" do
    create_travel!(guid: "avail-moving")

    result = availability.status

    refute result.available
    assert_equal ShipAvailability::CODE_IN_TRANSIT, result.reason_code
    assert_equal false, result.interdicted
    assert_nil result.required_action
    assert_equal true, result.in_transit
  end

  test "a ship parked away from its player reports a location mismatch code" do
    elsewhere = Location.create!(name: "Avail Elsewhere", classification: "city", star_system_name: "Stanton")
    @user_ship.update!(location_name: elsewhere.name)

    result = availability.status

    refute result.available
    assert_equal ShipAvailability::CODE_LOCATION_MISMATCH, result.reason_code
    assert_equal false, result.interdicted
    assert_nil result.required_action
  end

  test "an interdicted ship is still refused departure with the interdicted error code" do
    create_travel!(guid: "avail-refused").interdict!(10)

    error = assert_raises(TravelLifecycle::Error) { availability.validate_usable! }

    # Unchanged behaviour: blocking is correct, only the reporting got clearer.
    assert_equal "interdicted", error.code
  end
end
