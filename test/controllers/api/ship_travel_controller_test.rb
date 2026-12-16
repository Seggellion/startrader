require "test_helper"
require_relative "../../support/fake_rabbitmq"

class Api::ShipTravelControllerTest < ActionDispatch::IntegrationTest
  # These tests exercise identity/lifecycle/broker policy. Physical geometry
  # has its own real request/service fixtures in OrbitalIntegrationTest.
  def run
    calculator = Struct.new(:calculate).new(2)
    TravelTimeCalculator.stub(:new, calculator) { super }
  end

  setup do
    StarBitizenRun.delete_all
    ShipTravel.delete_all
    UserShipCargo.delete_all
    UserShip.delete_all
    ShardUser.delete_all
    User.delete_all
    Commodity.delete_all
    Ship.delete_all
    Shard.delete_all
    Location.delete_all
    Setting.delete_all

    Setting.create!(key: "interdiction_window_percent", value: "50", setting_type: "text")
    Setting.create!(key: "seconds_per_tick", value: "30", setting_type: "text")
    Setting.create!(key: "hours_per_tick", value: "1", setting_type: "text")
    Setting.create!(key: "secret_guid", value: "test-secret", setting_type: "text")

    ActiveRecord::Base.connection.execute("DELETE FROM ticks")
    Tick.create!(current_tick: 10, sequence: 1)

    @shard = Shard.create!(name: "TestShard", region: "us", channel_uuid: "shard-guid")
    @ship = Ship.create!(model: "Drake Cutter", slug: "drake-cutter", scu: 4, speed: 100)
    @from_location = Location.create!(name: "Orison", classification: "city", star_system_name: "Stanton")
    @to_location = Location.create!(name: "Area18", classification: "city", star_system_name: "Stanton")
  end

  test "create rejects a missing travel_guid" do
    post "/api/travel", params: { ship_travel: travel_payload.except(:travel_guid) }, as: :json

    assert_response :unprocessable_entity
    assert_equal({ "error" => "travel_guid is required." }, response_json)
    assert_equal 0, ShipTravel.count
  end

  test "create rejects a blank travel_guid" do
    post "/api/travel", params: { ship_travel: travel_payload(travel_guid: " ") }, as: :json

    assert_response :unprocessable_entity
    assert_equal({ "error" => "travel_guid is required." }, response_json)
    assert_equal 0, ShipTravel.count
  end

  test "create persists and returns travel_guid" do
    guid = "client-travel-guid-1"

    post "/api/travel", params: { ship_travel: travel_payload(travel_guid: guid) }, as: :json

    assert_response :success
    assert_equal guid, response_json["travel_guid"]
    assert_equal guid, ShipTravel.find_by!(travel_guid: guid).travel_guid
  end

  test "create resolves destination from short facility code" do
    destination = create_shubin_22_location

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-facility-code",
        to_location: "SM0-22"
      )
    }, as: :json

    assert_response :success
    assert_equal destination.name, response_json["destination"]
    assert_equal destination, ShipTravel.find_by!(travel_guid: "client-travel-guid-facility-code").to_location
  end

  test "create resolves destination from nickname-style location" do
    destination = create_shubin_22_location

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-shubin-22",
        to_location: "Shubin 22"
      )
    }, as: :json

    assert_response :success
    assert_equal destination.name, response_json["destination"]
    assert_equal destination, ShipTravel.find_by!(travel_guid: "client-travel-guid-shubin-22").to_location
  end

  test "create preserves whitespace case and ampersands in destination matching" do
    destination = Location.create!(
      name: "Dudley & Daughters",
      classification: "outpost",
      star_system_name: "Stanton"
    )

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-dudley",
        to_location: "  dUdLeY & dAuGhTeRs  "
      )
    }, as: :json

    assert_response :success
    assert_equal destination.name, response_json["destination"]
    assert_equal destination, ShipTravel.find_by!(travel_guid: "client-travel-guid-dudley").to_location
  end

  test "create preserves accented Unicode and typographic apostrophes in destination matching" do
    destination = Location.create!(
      name: "Maker's Point",
      classification: "outpost",
      star_system_name: "Stanton"
    )

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-makers-point",
        to_location: "M\u00E1ker\u2019s Point"
      )
    }, as: :json

    assert_response :success
    assert_equal destination.name, response_json["destination"]
    assert_equal destination, ShipTravel.find_by!(travel_guid: "client-travel-guid-makers-point").to_location
  end

  test "create returns not found for an unknown destination" do
    post "/api/travel", params: {
      ship_travel: travel_payload(to_location: "Not A Real Place")
    }, as: :json

    assert_response :not_found
    assert_equal({ "error" => "Location not found." }, response_json)
  end

  test "create resolves unqualified gateway destination within from location star system" do
    stanton_gateway_pyro, nyx_gateway_pyro, _nyx_gateway_stanton = create_gateway_locations

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-nyx-gateway",
        ship_guid: "333-333-333-335",
        from_location: stanton_gateway_pyro.name,
        to_location: "Nyx Gateway"
      )
    }, as: :json

    assert_response :success
    assert_equal "travel_started", response_json["status"]
    assert_equal nyx_gateway_pyro.name, response_json["destination"]

    travel = ShipTravel.find_by!(travel_guid: "client-travel-guid-nyx-gateway")
    assert_equal stanton_gateway_pyro, travel.from_location
    assert_equal nyx_gateway_pyro, travel.to_location
    assert_equal nyx_gateway_pyro.name, travel.to_location.name
  end

  test "create syncs missing user shard user and user ship from travel payload" do
    stanton_gateway_pyro, nyx_gateway_pyro, = create_gateway_locations
    caterpillar = Ship.create!(model: "Drake Caterpillar", slug: "caterpillar", scu: 576, speed: 80)

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-cold-sync",
        ship_guid: "333-333-333-335",
        ship_slug: caterpillar.slug,
        player_guid: "136591885",
        player_name: "Seggellion",
        shard_uuid: @shard.channel_uuid,
        from_location: stanton_gateway_pyro.name,
        to_location: "Nyx Gateway"
      )
    }, as: :json

    assert_response :success
    assert_equal "travel_started", response_json["status"]
    assert_equal nyx_gateway_pyro.name, response_json["destination"]

    user = User.find_by!(twitch_id: "136591885")
    shard_user = ShardUser.find_by!(user: user, shard: @shard)
    user_ship = UserShip.find_by!(guid: "333-333-333-335")
    travel = ShipTravel.find_by!(travel_guid: "client-travel-guid-cold-sync")

    assert_equal "Seggellion", user.username
    assert_equal "136591885", user.uid
    assert_equal @shard.name, shard_user.shard_name
    assert_equal user, user_ship.user
    assert_equal @shard, user_ship.shard
    assert_equal shard_user, user_ship.shard_user
    assert_equal caterpillar, user_ship.ship
    assert_equal caterpillar.slug, user_ship.ship_slug
    assert_equal 576, user_ship.total_scu
    assert_equal 0, user_ship.used_scu
    assert_equal stanton_gateway_pyro.name, user_ship.location_name
    assert_equal "in_transit", user_ship.status
    assert_equal user_ship, travel.user_ship
    assert_equal stanton_gateway_pyro, travel.from_location
    assert_equal nyx_gateway_pyro, travel.to_location
  end

  test "create updates existing player username and creates missing shard user" do
    stanton_gateway_pyro, nyx_gateway_pyro, = create_gateway_locations
    user = User.create!(
      username: "OldPilotName",
      twitch_id: "rename-player-guid",
      uid: "rename-player-guid",
      user_type: "player"
    )

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-rename-sync",
        ship_guid: "rename-sync-ship-guid",
        player_guid: user.twitch_id,
        player_name: "NewPilotName",
        from_location: stanton_gateway_pyro.name,
        to_location: nyx_gateway_pyro.name
      )
    }, as: :json

    assert_response :success
    assert_equal "NewPilotName", user.reload.username
    assert ShardUser.exists?(user: user, shard: @shard)
  end

  test "create does not silently steal a user ship from another player" do
    stanton_gateway_pyro, _nyx_gateway_pyro, = create_gateway_locations
    owner = User.create!(
      username: "OwnerPilot",
      twitch_id: "owner-player-guid",
      uid: "owner-player-guid",
      user_type: "player"
    )
    owner_shard_user = ShardUser.create!(user: owner, shard: @shard, shard_name: @shard.name)
    UserShip.create!(
      user: owner,
      ship: @ship,
      shard: @shard,
      shard_user: owner_shard_user,
      shard_name: @shard.name,
      guid: "owned-by-someone-else",
      ship_slug: @ship.slug,
      location: stanton_gateway_pyro,
      total_scu: @ship.scu,
      used_scu: 0
    )

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-ship-theft",
        ship_guid: "owned-by-someone-else",
        player_guid: "requesting-player-guid",
        player_name: "RequestingPilot",
        from_location: stanton_gateway_pyro.name,
        to_location: "Nyx Gateway"
      )
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal({ "error" => "Ship does not belong to this player", "code" => "invalid_request" }, response_json)
    assert_nil ShipTravel.find_by(travel_guid: "client-travel-guid-ship-theft")
  end

  test "create does not silently use a user ship from another shard" do
    stanton_gateway_pyro, _nyx_gateway_pyro, = create_gateway_locations
    other_shard = Shard.create!(name: "OtherShard", region: "us", channel_uuid: "other-shard-guid")
    user = User.create!(
      username: "ShardMismatchPilot",
      twitch_id: "shard-mismatch-player-guid",
      uid: "shard-mismatch-player-guid",
      user_type: "player"
    )
    other_shard_user = ShardUser.create!(user: user, shard: other_shard, shard_name: other_shard.name)
    UserShip.create!(
      user: user,
      ship: @ship,
      shard: other_shard,
      shard_user: other_shard_user,
      shard_name: other_shard.name,
      guid: "wrong-shard-ship-guid",
      ship_slug: @ship.slug,
      location: stanton_gateway_pyro,
      total_scu: @ship.scu,
      used_scu: 0
    )

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-wrong-shard",
        ship_guid: "wrong-shard-ship-guid",
        player_guid: user.twitch_id,
        player_name: user.username,
        from_location: stanton_gateway_pyro.name,
        to_location: "Nyx Gateway"
      )
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal({ "error" => "Ship does not belong to this shard", "code" => "invalid_request" }, response_json)
    assert_nil ShipTravel.find_by(travel_guid: "client-travel-guid-wrong-shard")
  end

  test "create accepts full parenthetical gateway destination" do
    stanton_gateway_pyro, nyx_gateway_pyro, = create_gateway_locations

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-nyx-gateway-full",
        ship_guid: "333-333-333-336",
        from_location: stanton_gateway_pyro.name,
        to_location: "Nyx Gateway (Pyro)"
      )
    }, as: :json

    assert_response :success
    assert_equal nyx_gateway_pyro.name, response_json["destination"]
    assert_equal nyx_gateway_pyro, ShipTravel.find_by!(travel_guid: "client-travel-guid-nyx-gateway-full").to_location
  end

  test "create scopes unqualified gateway destination to current system" do
    stanton_gateway_pyro, nyx_gateway_pyro, nyx_gateway_stanton = create_gateway_locations

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-scoped-nyx-gateway",
        ship_guid: "333-333-333-337",
        from_location: stanton_gateway_pyro.name,
        to_location: "Nyx Gateway"
      )
    }, as: :json

    assert_response :success
    travel = ShipTravel.find_by!(travel_guid: "client-travel-guid-scoped-nyx-gateway")
    assert_equal nyx_gateway_pyro, travel.to_location
    refute_equal nyx_gateway_stanton, travel.to_location
  end

  test "create ignores stale parenthetical gateway destination system and scopes to current system" do
    terra_gateway_stanton = create_gateway("Terra Gateway (Stanton)", "Stanton")
    pyro_gateway_stanton = create_gateway("Pyro Gateway (Stanton)", "Stanton")
    pyro_gateway_nyx = create_gateway("Pyro Gateway (Nyx)", "Nyx")

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-stale-destination-suffix",
        ship_guid: "333-333-333-stale-suffix",
        from_location: "Terra Gateway (Stanton)",
        to_location: "Pyro Gateway (Nyx)"
      )
    }, as: :json

    assert_response :success
    assert_equal "travel_started", response_json["status"]
    assert_equal pyro_gateway_stanton.name, response_json["destination"]
    refute_equal "You cannot travel outside your current star system.", response_json["error"]

    travel = ShipTravel.find_by!(travel_guid: "client-travel-guid-stale-destination-suffix")
    assert_equal terra_gateway_stanton, travel.from_location
    assert_equal pyro_gateway_stanton, travel.to_location
    refute_equal pyro_gateway_nyx, travel.to_location
  end

  test "create still resolves gateway destination variants in current system" do
    terra_gateway_stanton = create_gateway("Terra Gateway (Stanton)", "Stanton")
    pyro_gateway_stanton = create_gateway("Pyro Gateway (Stanton)", "Stanton")
    create_gateway("Pyro Gateway (Nyx)", "Nyx")

    [
      ["Pyro Gateway", "client-travel-guid-pyro-unqualified"],
      ["Pyro Gateway (Stanton)", "client-travel-guid-pyro-local-suffix"]
    ].each do |destination_name, travel_guid|
      post "/api/travel", params: {
        ship_travel: travel_payload(
          travel_guid: travel_guid,
          ship_guid: "333-333-333-#{travel_guid}",
          player_guid: "player-#{travel_guid}",
          player_name: "Pilot-#{travel_guid}",
          from_location: terra_gateway_stanton.name,
          to_location: destination_name
        )
      }, as: :json

      assert_response :success
      assert_equal pyro_gateway_stanton.name, response_json["destination"]
      travel = ShipTravel.find_by!(travel_guid: travel_guid)
      assert_equal terra_gateway_stanton, travel.from_location
      assert_equal pyro_gateway_stanton, travel.to_location
    end
  end

  test "create accepts unqualified from location matching existing current gateway" do
    _stanton_gateway_pyro, nyx_gateway_pyro, = create_gateway_locations
    terra_gateway_pyro = create_gateway("Terra Gateway (Pyro)", "Pyro")
    create_gateway("Terra Gateway (Stanton)", "Stanton")
    user_ship = create_existing_synced_ship_at(nyx_gateway_pyro, guid: "nyx-current-ship-guid")

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-unqualified-from",
        ship_guid: user_ship.guid,
        player_guid: user_ship.user.twitch_id,
        player_name: user_ship.user.username,
        from_location: "Nyx Gateway",
        to_location: "terra gateway"
      )
    }, as: :json

    assert_response :success
    assert_equal "travel_started", response_json["status"]
    assert_equal terra_gateway_pyro.name, response_json["destination"]

    travel = ShipTravel.find_by!(travel_guid: "client-travel-guid-unqualified-from")
    assert_equal nyx_gateway_pyro, travel.from_location
    assert_equal terra_gateway_pyro, travel.to_location
  end

  test "create accepts lowercase from location matching existing current gateway" do
    _stanton_gateway_pyro, nyx_gateway_pyro, = create_gateway_locations
    terra_gateway_pyro = create_gateway("Terra Gateway (Pyro)", "Pyro")
    user_ship = create_existing_synced_ship_at(nyx_gateway_pyro, guid: "lowercase-from-ship-guid")

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-lowercase-from",
        ship_guid: user_ship.guid,
        player_guid: user_ship.user.twitch_id,
        player_name: user_ship.user.username,
        from_location: "nyx gateway",
        to_location: "terra gateway"
      )
    }, as: :json

    assert_response :success
    assert_equal terra_gateway_pyro.name, response_json["destination"]
  end

  test "create accepts full parenthetical from location matching existing current gateway" do
    _stanton_gateway_pyro, nyx_gateway_pyro, = create_gateway_locations
    terra_gateway_pyro = create_gateway("Terra Gateway (Pyro)", "Pyro")
    user_ship = create_existing_synced_ship_at(nyx_gateway_pyro, guid: "full-from-ship-guid")

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-full-from",
        ship_guid: user_ship.guid,
        player_guid: user_ship.user.twitch_id,
        player_name: user_ship.user.username,
        from_location: "Nyx Gateway (Pyro)",
        to_location: "Terra Gateway"
      )
    }, as: :json

    assert_response :success
    assert_equal terra_gateway_pyro.name, response_json["destination"]
  end

  test "create rejects request location conflicting with stored location" do
    stanton_gateway_pyro, nyx_gateway_pyro, = create_gateway_locations
    terra_gateway_pyro = create_gateway("Terra Gateway (Pyro)", "Pyro")
    user_ship = create_existing_synced_ship_at(nyx_gateway_pyro, guid: "different-from-ship-guid")

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-different-from",
        ship_guid: user_ship.guid,
        player_guid: user_ship.user.twitch_id,
        player_name: user_ship.user.username,
        from_location: "Stanton Gateway",
        to_location: "Terra Gateway"
      )
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal "from_location does not match the player's current location.", response_json["error"]
    assert_nil ShipTravel.find_by(travel_guid: "client-travel-guid-different-from")
    assert_equal nyx_gateway_pyro.name, user_ship.reload.location_name
  end

  test "create rejects ambiguous unqualified from location when ship has no current location" do
    create_gateway_locations
    Ship.create!(model: "Drake Caterpillar", slug: "caterpillar", scu: 576, speed: 80)

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-ambiguous-from",
        ship_guid: "ambiguous-from-ship-guid",
        ship_slug: "caterpillar",
        player_guid: "ambiguous-from-player-guid",
        player_name: "AmbiguousPilot",
        from_location: "Nyx Gateway",
        to_location: "Terra Gateway"
      )
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal({ "error" => "from_location is ambiguous without a current ship location." }, response_json)
    assert_nil ShipTravel.find_by(travel_guid: "client-travel-guid-ambiguous-from")
  end

  test "create uses existing ship location star system for destination resolution" do
    stanton_gateway_pyro, nyx_gateway_pyro, = create_gateway_locations
    user = User.create!(
      username: "ExistingPilot",
      twitch_id: "existing-pilot-twitch",
      uid: "existing-pilot-guid",
      user_type: "player"
    )
    shard_user = ShardUser.create!(user: user, shard: @shard, shard_name: @shard.name)
    user_ship = UserShip.create!(
      user: user,
      ship: @ship,
      shard: @shard,
      shard_user: shard_user,
      shard_name: @shard.name,
      guid: "existing-location-ship-guid",
      ship_slug: @ship.slug,
      location: stanton_gateway_pyro,
      total_scu: @ship.scu,
      used_scu: 0
    )

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-existing-location",
        ship_guid: user_ship.guid,
        player_guid: user.twitch_id,
        player_name: user.username,
        from_location: nil,
        to_location: "Nyx Gateway"
      )
    }, as: :json

    assert_response :success
    assert_equal nyx_gateway_pyro.name, response_json["destination"]
  end

  test "create rejects a stale full parenthetical source conflicting with stored location" do
    pyro_gateway_stanton = create_gateway("Pyro Gateway (Stanton)", "Stanton")
    everus = Location.create!(
      name: "Everus Harbor",
      classification: "space_station",
      star_system_name: "Stanton"
    )
    user = User.create!(
      username: "MismatchPilot",
      twitch_id: "mismatch-pilot-twitch",
      uid: "mismatch-pilot-guid",
      user_type: "player"
    )
    shard_user = ShardUser.create!(user: user, shard: @shard, shard_name: @shard.name)
    user_ship = UserShip.create!(
      user: user,
      ship: @ship,
      shard: @shard,
      shard_user: shard_user,
      shard_name: @shard.name,
      guid: "mismatch-location-ship-guid",
      ship_slug: @ship.slug,
      location: @to_location,
      total_scu: @ship.scu,
      used_scu: 0
    )

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-location-mismatch",
        ship_guid: user_ship.guid,
        player_guid: user.twitch_id,
        player_name: user.username,
        from_location: "Pyro Gateway (Stanton)",
        to_location: "Everus Harbor"
      )
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal "from_location does not match the player's current location.", response_json["error"]
    assert_nil ShipTravel.find_by(travel_guid: "client-travel-guid-location-mismatch")
    assert_equal @to_location.name, user_ship.reload.location_name
  end

  test "create infers from and to star system from paired unqualified gateway names" do
    terra_gateway_stanton = create_gateway("Terra Gateway (Stanton)", "Stanton")
    pyro_gateway_stanton = create_gateway("Pyro Gateway (Stanton)", "Stanton")
    create_gateway("Terra Gateway (Pyro)", "Pyro")
    Ship.create!(model: "Drake Caterpillar", slug: "caterpillar", scu: 576, speed: 80)

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-paired-gateways",
        ship_guid: "333-333-333-335",
        ship_slug: "caterpillar",
        player_guid: "136591885",
        player_name: "Seggellion",
        from_location: "terra gateway",
        to_location: "pyro gateway"
      )
    }, as: :json

    assert_response :success

    user_ship = UserShip.find_by!(guid: "333-333-333-335")
    travel = ShipTravel.find_by!(travel_guid: "client-travel-guid-paired-gateways")
    assert_equal terra_gateway_stanton, travel.from_location
    assert_equal pyro_gateway_stanton, travel.to_location
    assert_equal terra_gateway_stanton.name, user_ship.location_name
  end

  test "create rejects from location sync while ship has active travel" do
    stanton_gateway_pyro, nyx_gateway_pyro, = create_gateway_locations
    terra_gateway_pyro = create_gateway("Terra Gateway (Pyro)", "Pyro")
    user_ship = create_existing_synced_ship_at(nyx_gateway_pyro, guid: "active-override-ship-guid")
    ShipTravel.create!(
      user_ship: user_ship,
      from_location: nyx_gateway_pyro,
      to_location: terra_gateway_pyro,
      travel_guid: "already-active-travel-guid",
      departure_tick: 10,
      arrival_tick: 20,
      total_duration_ticks: 10,
      interdict_window_percent: 50
    )

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-active-override",
        ship_guid: user_ship.guid,
        player_guid: user_ship.user.twitch_id,
        player_name: user_ship.user.username,
        from_location: stanton_gateway_pyro.name,
        to_location: terra_gateway_pyro.name
      )
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal({ "error" => "Ship is already in transit.", "code" => "in_transit" }, response_json)
    assert_equal nyx_gateway_pyro.name, user_ship.reload.location_name
    assert_nil ShipTravel.find_by(travel_guid: "client-travel-guid-active-override")
  end

  test "create normalizes exact parenthetical destination names into the current star system" do
    stanton_gateway_pyro, _nyx_gateway_pyro, nyx_gateway_stanton = create_gateway_locations

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-cross-system-gateway",
        ship_guid: "333-333-333-338",
        from_location: stanton_gateway_pyro.name,
        to_location: nyx_gateway_stanton.name
      )
    }, as: :json

    assert_response :success
    assert_equal "Nyx Gateway (Pyro)", response_json["destination"]
    travel = ShipTravel.find_by!(travel_guid: "client-travel-guid-cross-system-gateway")
    assert_equal stanton_gateway_pyro, travel.from_location
    refute_equal nyx_gateway_stanton, travel.to_location
    assert_equal "Pyro", travel.to_location.star_system_name
  end

  test "create rejects outside-system destination when no normalized match exists in current system" do
    stanton_gateway_pyro, = create_gateway_locations
    terra_gateway_stanton = create_gateway("Terra Gateway (Stanton)", "Stanton")

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "client-travel-guid-no-local-destination",
        ship_guid: "333-333-333-no-local-destination",
        from_location: stanton_gateway_pyro.name,
        to_location: terra_gateway_stanton.name
      )
    }, as: :json

    assert_response :not_found
    assert_equal({ "error" => "Location not found." }, response_json)
    assert_nil ShipTravel.find_by(travel_guid: "client-travel-guid-no-local-destination")
  end

  test "location response includes travel_guid while in transit" do
    guid = "client-travel-guid-2"
    post "/api/travel", params: { ship_travel: travel_payload(travel_guid: guid) }, as: :json
    user_ship_id = response_json["user_ship_id"]

    get "/api/location/#{user_ship_id}"
      TravelArrivalDispatchJob.perform_now

    assert_response :success
    assert_equal true, response_json["in_transit"]
    assert_equal guid, response_json["travel_guid"]
  end

  test "arrival response includes the original travel_guid and is idempotent" do
    guid = "client-travel-guid-3"
    post "/api/travel", params: { ship_travel: travel_payload(travel_guid: guid) }, as: :json
    travel = ShipTravel.find_by!(travel_guid: guid)
    Tick.instance.update_columns(current_tick: travel.arrival_tick, sequence: travel.arrival_tick)

    sent_reports = 0
    RabbitmqSender.stub(:send_arrival_event, ->(_travel) { sent_reports += 1 }) do
      get "/api/location/#{travel.user_ship_id}"
      TravelArrivalDispatchJob.perform_now
      assert_response :success
      assert_equal false, response_json["in_transit"]
      assert_equal true, response_json["arrived"]
      assert_equal @to_location.name, response_json["location"]
      assert_equal guid, response_json["travel_guid"]

      get "/api/location/#{travel.user_ship_id}"
      TravelArrivalDispatchJob.perform_now
      assert_response :success
      assert_equal false, response_json["in_transit"]
      assert_equal @to_location.name, response_json["location"]
      assert_nil response_json["travel_guid"]
    end

    assert_equal 1, sent_reports
    refute ShipTravel.exists?(travel.id)
  end

  test "interdicted paused and resumed travel preserves travel_guid" do
    guid = "client-travel-guid-4"
    post "/api/travel", params: { ship_travel: travel_payload(travel_guid: guid) }, as: :json
    travel = ShipTravel.find_by!(travel_guid: guid)

    post "/api/user_ships/#{travel.user_ship.guid}/interdict"
    assert_response :success
    assert_equal guid, response_json["travel_guid"]
    assert_equal [], response_json["user_ship_cargo"]

    get "/api/location/#{travel.user_ship_id}"
      TravelArrivalDispatchJob.perform_now
    assert_response :success
    assert_equal false, response_json["in_transit"]
    assert_equal true, response_json["paused"]
    assert_equal guid, response_json["travel_guid"]

    post "/api/user_ships/#{travel.user_ship.guid}/resume"
    assert_response :success
    assert_equal guid, response_json["travel_guid"]
    assert_equal guid, travel.reload.travel_guid
  end

  test "interdict by guid includes user ship cargo in the existing cargo JSON shape" do
    guid = "client-travel-guid-with-cargo"
    post "/api/travel", params: { ship_travel: travel_payload(travel_guid: guid) }, as: :json
    travel = ShipTravel.find_by!(travel_guid: guid)
    commodity = Commodity.create!(name: "Agricium", is_sellable: true)
    UserShipCargo.create!(
      user_ship: travel.user_ship,
      commodity: commodity,
      commodity_name: commodity.name,
      scu: 2,
      buy_price: 27.50
    )

    expected_cargo = TradeService.user_ship_cargo_json(travel.user_ship).as_json

    post "/api/user_ships/#{travel.user_ship.guid}/interdict"

    assert_response :success
    assert_equal "interdicted", response_json["status"]
    assert_equal guid, response_json["travel_guid"]
    assert_equal expected_cargo, response_json["user_ship_cargo"]
    assert_equal [{ "commodity_name" => "Agricium", "scu" => 2 }], response_json["user_ship_cargo"]
    response_json["user_ship_cargo"].each do |cargo|
      refute_includes cargo.keys, "id"
      refute_includes cargo.keys, "commodity_id"
      refute_includes cargo.keys, "created_at"
      refute_includes cargo.keys, "updated_at"
    end
  end

  test "interdict by guid returns an empty cargo array when the ship has no cargo" do
    guid = "client-travel-guid-empty-cargo"
    post "/api/travel", params: { ship_travel: travel_payload(travel_guid: guid) }, as: :json
    travel = ShipTravel.find_by!(travel_guid: guid)

    post "/api/user_ships/#{travel.user_ship.guid}/interdict"

    assert_response :success
    assert_equal "interdicted", response_json["status"]
    assert_equal guid, response_json["travel_guid"]
    assert_equal [], response_json["user_ship_cargo"]
  end

  test "interdictable index returns the client-facing response shape" do
    user = User.create!(
      username: "Seggellion",
      twitch_id: "seggellion-twitch",
      uid: "seggellion-guid",
      user_type: "player"
    )
    user_ship = UserShip.create!(
      user: user,
      ship: @ship,
      shard: @shard,
      shard_name: @shard.name,
      guid: "ship-guid-for-interdictable",
      ship_slug: @ship.slug,
      location: @from_location,
      total_scu: @ship.scu,
      used_scu: 0,
      status: "in_transit"
    )
    ShipTravel.create!(
      user_ship: user_ship,
      from_location: @from_location,
      to_location: @to_location,
      travel_guid: "travel-guid-for-interdictable",
      departure_tick: 8,
      arrival_tick: 10,
      total_duration_ticks: 2,
      interdict_window_percent: 50
    )

    get "/api/interdictable_ships"

    assert_response :success
    assert_equal 10, response_json["current_tick"]
    assert_equal 1, response_json["count"]
    assert_kind_of Array, response_json["ships"]

    ship = response_json["ships"].first
    expected_keys = %w[
      travel_guid ship_guid ship_model player_name shard_name shard_uuid
      from_location to_location phase departure_tick arrival_tick total_duration
      windows ticks_to_arrival progress
    ]
    assert_equal expected_keys.sort, ship.keys.sort

    assert_equal "travel-guid-for-interdictable", ship["travel_guid"]
    assert_equal "ship-guid-for-interdictable", ship["ship_guid"]
    assert_equal @ship.model, ship["ship_model"]
    assert_equal "Seggellion", ship["player_name"]
    assert_equal @shard.name, ship["shard_name"]
    assert_equal @shard.channel_uuid, ship["shard_uuid"]
    assert_equal @from_location.name, ship["from_location"]
    assert_equal @to_location.name, ship["to_location"]
    assert_equal "arrival", ship["phase"]
    assert_equal 8, ship["departure_tick"]
    assert_equal 10, ship["arrival_tick"]
    assert_equal 2, ship["total_duration"]
    assert_equal [8, 8], ship.dig("windows", "departure")
    assert_equal [10, 10], ship.dig("windows", "arrival")
    assert_equal 0, ship["ticks_to_arrival"]
    assert_equal 1.0, ship["progress"]

    %w[ship_travel_id ship_name player shard from to window_percent].each do |removed_key|
      refute_includes ship, removed_key
    end
  end

  test "duplicate travel_guid is rejected" do
    guid = "client-travel-guid-5"
    post "/api/travel", params: { ship_travel: travel_payload(travel_guid: guid) }, as: :json
    assert_response :success

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: guid,
        ship_guid: "second-ship-guid",
        player_guid: "second-player-guid",
        player_name: "SecondPilot"
      )
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal "request_conflict", response_json["code"]
    assert_equal 1, ShipTravel.where(travel_guid: guid).count
  end

  test "cancel rejects request with no secret guid" do
    user = create_cancel_user
    user_ship, _travel = create_active_cancel_travel(user: user)

    delete "/api/cancel", params: cancel_payload(player_guid: user.uid, ship_guid: user_ship.guid), as: :json

    assert_response :unauthorized
    assert_equal({ "error" => "Unauthorized" }, response_json)
    assert_equal 1, ShipTravel.count
  end

  test "cancel rejects request with invalid secret guid" do
    user = create_cancel_user
    user_ship, _travel = create_active_cancel_travel(user: user)

    delete "/api/cancel",
      params: cancel_payload(player_guid: user.uid, ship_guid: user_ship.guid),
      headers: { "X-Secret-Guid" => "wrong-secret" },
      as: :json

    assert_response :unauthorized
    assert_equal({ "error" => "Unauthorized" }, response_json)
    assert_equal 1, ShipTravel.count
  end

  test "cancel succeeds with valid secret guid header" do
    user = create_cancel_user
    user_ship, travel = create_active_cancel_travel(user: user)

    assert_difference "ShipTravel.count", -1 do
      delete "/api/cancel",
        params: cancel_payload(player_guid: user.uid, ship_guid: user_ship.guid),
        headers: { "X-Secret-Guid" => "test-secret" },
        as: :json
    end

    assert_response :success
    assert_equal "travel_cancelled", response_json["status"]
    assert_equal user_ship.id, response_json["user_ship_id"]
    assert_equal user_ship.guid, response_json["ship_guid"]
    assert_equal travel.travel_guid, response_json["travel_guid"]
    assert_equal @shard.channel_uuid, response_json["channel_uuid"]
    assert_equal "aimlessly floating in space", user_ship.reload.status
  end

  test "cancel succeeds with valid secret guid param" do
    user = create_cancel_user
    user_ship, _travel = create_active_cancel_travel(user: user)

    assert_difference "ShipTravel.count", -1 do
      delete "/api/cancel",
        params: cancel_payload(player_guid: user.uid, ship_guid: user_ship.guid, secret_guid: "test-secret"),
        as: :json
    end

    assert_response :success
    assert_equal "travel_cancelled", response_json["status"]
  end

  test "cancel rerun after successful cancellation returns active travel not found" do
    user = create_cancel_user
    user_ship, _travel = create_active_cancel_travel(user: user)

    delete "/api/cancel",
      params: cancel_payload(player_guid: user.uid, ship_guid: user_ship.guid),
      headers: { "X-Secret-Guid" => "test-secret" },
      as: :json
    assert_response :success

    delete "/api/cancel",
      params: cancel_payload(player_guid: user.uid, ship_guid: user_ship.guid),
      headers: { "X-Secret-Guid" => "test-secret" },
      as: :json

    assert_response :not_found
    assert_equal({ "error" => "Active travel not found." }, response_json)
    assert_equal "aimlessly floating in space", user_ship.reload.status
  end

  test "cancel requires shard uuid" do
    user = create_cancel_user
    user_ship, _travel = create_active_cancel_travel(user: user)

    delete "/api/cancel",
      params: cancel_payload(player_guid: user.uid, ship_guid: user_ship.guid).except(:shard_uuid),
      headers: { "X-Secret-Guid" => "test-secret" },
      as: :json

    assert_response :unprocessable_entity
    assert_equal({ "error" => "shard_uuid is required." }, response_json)
    assert_equal 1, ShipTravel.count
  end

  test "cancel does not accept legacy shard name matching" do
    user = create_cancel_user
    user_ship, _travel = create_active_cancel_travel(user: user)

    delete "/api/cancel",
      params: {
        player_guid: user.uid,
        ship_guid: user_ship.guid,
        shard: @shard.name
      },
      headers: { "X-Secret-Guid" => "test-secret" },
      as: :json

    assert_response :unprocessable_entity
    assert_equal({ "error" => "shard_uuid is required." }, response_json)
    assert_equal 1, ShipTravel.count
  end

  test "cancel resolves shard by channel uuid" do
    user = create_cancel_user
    user_ship, _travel = create_active_cancel_travel(user: user)

    delete "/api/cancel",
      params: cancel_payload(player_guid: user.uid, ship_guid: user_ship.guid, shard_uuid: @shard.channel_uuid),
      headers: { "X-Secret-Guid" => "test-secret" },
      as: :json

    assert_response :success
    assert_equal @shard.channel_uuid, response_json["channel_uuid"]
  end

  test "cancel only cancels the intended active travel" do
    user = create_cancel_user
    first_ship, first_travel = create_active_cancel_travel(
      user: user,
      ship_guid: "cancel-ship-guid-1",
      travel_guid: "cancel-travel-guid-1"
    )
    _second_ship, second_travel = create_active_cancel_travel(
      user: user,
      ship_guid: "cancel-ship-guid-2",
      travel_guid: "cancel-travel-guid-2"
    )

    delete "/api/cancel",
      params: cancel_payload(player_guid: user.uid, ship_guid: first_ship.guid),
      headers: { "X-Secret-Guid" => "test-secret" },
      as: :json

    assert_response :success
    assert_equal first_travel.travel_guid, response_json["travel_guid"]
    assert_nil ShipTravel.find_by(id: first_travel.id)
    assert_equal second_travel, ShipTravel.find_by(id: second_travel.id)
  end

  test "cancel errors instead of cancelling arbitrarily when multiple active travels match" do
    user = create_cancel_user
    create_active_cancel_travel(user: user, ship_guid: "cancel-ship-guid-1", travel_guid: "cancel-travel-guid-1")
    create_active_cancel_travel(user: user, ship_guid: "cancel-ship-guid-2", travel_guid: "cancel-travel-guid-2")

    delete "/api/cancel",
      params: cancel_payload(player_guid: user.uid),
      headers: { "X-Secret-Guid" => "test-secret" },
      as: :json

    assert_response :unprocessable_entity
    assert_equal(
      { "error" => "Multiple active travels match this request. Provide ship_guid or travel_guid." },
      response_json
    )
    assert_equal 2, ShipTravel.count
  end

  test "ship switching cannot teleport player to a remote ship location" do
    terra = Location.create!(name: "Terra", classification: "planet", star_system_name: "Terra")
    pyro = Location.create!(name: "Pyro", classification: "planet", star_system_name: "Terra")
    hurston = Location.create!(name: "Hurston", classification: "planet", star_system_name: "Terra")
    hull_e = Ship.create!(model: "MISC Hull E", slug: "misc-hull-e", scu: 98_304, speed: 80)
    jump = Ship.create!(model: "Origin 890 Jump", slug: "origin-890-jump", scu: 484, speed: 90)
    user = User.create!(
      username: "DefectPilot",
      twitch_id: "defect-player-guid",
      uid: "defect-player-guid",
      user_type: "player"
    )
    shard_user = ShardUser.create!(user: user, shard: @shard, shard_name: @shard.name)
    shard_user.update_current_location!(terra)
    hull_user_ship = UserShip.create!(
      user: user,
      ship: hull_e,
      shard: @shard,
      shard_user: shard_user,
      shard_name: @shard.name,
      guid: "hull-e-guid",
      ship_slug: hull_e.slug,
      location_name: terra.name,
      total_scu: hull_e.scu,
      used_scu: 0
    )
    jump_user_ship = UserShip.create!(
      user: user,
      ship: jump,
      shard: @shard,
      shard_user: shard_user,
      shard_name: @shard.name,
      guid: "890j-guid",
      ship_slug: jump.slug,
      location_name: pyro.name,
      total_scu: jump.scu,
      used_scu: 0
    )

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "hull-e-terra-pyro",
        ship_guid: hull_user_ship.guid,
        ship_slug: hull_e.slug,
        player_guid: user.uid,
        player_name: user.username,
        from_location: terra.name,
        to_location: pyro.name
      )
    }, as: :json

    assert_response :success
    hull_travel = ShipTravel.find_by!(travel_guid: "hull-e-terra-pyro")
    arrive!(hull_travel)
    assert_equal pyro.name, hull_user_ship.reload.location_name
    assert_equal pyro.name, shard_user.reload.current_location_name

    post "/api/status", params: status_payload(user, jump_user_ship, jump), as: :json
    assert_response :success

    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "890j-pyro-hurston",
        ship_guid: jump_user_ship.guid,
        ship_slug: jump.slug,
        player_guid: user.uid,
        player_name: user.username,
        from_location: pyro.name,
        to_location: hurston.name
      )
    }, as: :json

    assert_response :success
    jump_travel = ShipTravel.find_by!(travel_guid: "890j-pyro-hurston")
    arrive!(jump_travel)
    assert_equal hurston.name, jump_user_ship.reload.location_name
    assert_equal hurston.name, shard_user.reload.current_location_name
    assert_equal pyro.name, hull_user_ship.reload.location_name

    assert_no_difference("ShipTravel.count") do
      post "/api/status", params: status_payload(user, hull_user_ship, hull_e), as: :json
    end

    # Status returns the inventory successfully; remote ships remain unusable.
    assert_response :success
    assert_equal hurston.name, shard_user.reload.current_location_name
    assert_equal pyro.name, hull_user_ship.reload.location_name

    post "/api/status", params: status_payload(user, jump_user_ship, jump), as: :json
    assert_response :success
    hull_status = response_json["ships"].detect { |ship| ship["guid"] == hull_user_ship.guid }
    assert_equal false, hull_status["available_at_player_location"]
    assert_equal pyro.name, hull_status["location"]
    assert_equal "Ship is at Pyro, but player is at Hurston.", hull_status["unavailable_reason"]
  end

  test "create rejects travel for a ship away from the player location" do
    shard_user, user_ship = create_located_player_and_ship(
      player_location: @to_location,
      ship_location: @from_location
    )

    assert_no_difference("ShipTravel.count") do
      post "/api/travel", params: {
        ship_travel: travel_payload(
          travel_guid: "remote-ship-travel",
          ship_guid: user_ship.guid,
          player_guid: user_ship.user.uid,
          player_name: user_ship.user.username,
          from_location: @from_location.name,
          to_location: @to_location.name
        )
      }, as: :json
    end

    assert_response :unprocessable_entity
    assert_equal "Ship is at Orison, but player is at Area18.", response_json["error"]
    assert_equal @to_location.name, shard_user.reload.current_location_name
    assert_equal @from_location.name, user_ship.reload.location_name
  end

  test "create rejects travel for a paused ship" do
    shard_user, user_ship = create_located_player_and_ship(
      player_location: @from_location,
      ship_location: @from_location
    )
    ShipTravel.create!(
      user_ship: user_ship,
      from_location: @from_location,
      to_location: @to_location,
      travel_guid: "paused-travel-guid",
      departure_tick: 10,
      arrival_tick: 0,
      total_duration_ticks: 10,
      interdict_window_percent: 50,
      is_paused: true,paused_at_tick:16,last_interdicted_tick:16,interdiction_count:1,
      remaining_ticks_from_arrival: 4
    )

    assert_no_difference("ShipTravel.count") do
      post "/api/travel", params: {
        ship_travel: travel_payload(
          travel_guid: "new-paused-ship-travel",
          ship_guid: user_ship.guid,
          player_guid: user_ship.user.uid,
          player_name: user_ship.user.username
        )
      }, as: :json
    end

    assert_response :unprocessable_entity
    assert_equal "interdicted", response_json["code"]
    assert_equal @from_location.name, shard_user.reload.current_location_name
  end

  test "create processes long past arrival before starting a new travel" do
    shard_user, user_ship = create_located_player_and_ship(
      player_location: @from_location,
      ship_location: @from_location,
      status: "in_transit"
    )
    stale_travel = ShipTravel.create!(
      user_ship: user_ship,
      from_location: @from_location,
      to_location: @to_location,
      travel_guid: "long-past-travel-guid",
      departure_tick: 1,
      arrival_tick: 2,
      total_duration_ticks: 1,
      interdict_window_percent: 50
    )
    new_destination = Location.create!(name: "Lorville", classification: "city", star_system_name: "Stanton")

    RabbitmqSender.stub(:send_arrival_event, nil) do
    post "/api/travel", params: {
      ship_travel: travel_payload(
        travel_guid: "after-stale-arrival-travel",
        ship_guid: user_ship.guid,
        player_guid: user_ship.user.uid,
        player_name: user_ship.user.username,
        from_location: @to_location.name,
        to_location: new_destination.name
      )
    }, as: :json
    end

    assert_response :success
    refute ShipTravel.exists?(stale_travel.id)
    assert_equal @to_location.name, shard_user.reload.current_location_name
    assert_equal @to_location.name, ShipTravel.find_by!(travel_guid: "after-stale-arrival-travel").from_location.name
  end

  test "create rejects known player ship with unknown ship location" do
    shard_user, user_ship = create_located_player_and_ship(
      player_location: @from_location,
      ship_location: nil
    )

    assert_no_difference("ShipTravel.count") do
      post "/api/travel", params: {
        ship_travel: travel_payload(
          travel_guid: "unknown-ship-location-travel",
          ship_guid: user_ship.guid,
          player_guid: user_ship.user.uid,
          player_name: user_ship.user.username
        )
      }, as: :json
    end

    assert_response :unprocessable_entity
    assert_equal "Ship location is unknown; initialize the ship with *status before use.", response_json["error"]
    assert_equal @from_location.name, shard_user.reload.current_location_name
  end

  # --- RabbitMQ environment routing ---------------------------------------

  test "create without rabbitmq keeps the existing production behaviour" do
    post "/api/travel", params: { ship_travel: travel_payload(travel_guid: "rabbitmq-default") }, as: :json

    assert_response :success
    assert_equal "prod", response_json["rabbitmq"]
    assert_equal "prod", ShipTravel.find_by!(travel_guid: "rabbitmq-default").rabbitmq_environment
  end

  test "create with rabbitmq=prod records the production environment" do
    post "/api/travel?rabbitmq=prod",
      params: { ship_travel: travel_payload(travel_guid: "rabbitmq-prod") }, as: :json

    assert_response :success
    assert_equal "prod", response_json["rabbitmq"]
    assert_equal "prod", ShipTravel.find_by!(travel_guid: "rabbitmq-prod").rabbitmq_environment
  end

  test "create with rabbitmq=dev records the development environment" do
    post "/api/travel?rabbitmq=dev",
      params: { ship_travel: travel_payload(travel_guid: "rabbitmq-dev") }, as: :json

    assert_response :success
    assert_equal "dev", response_json["rabbitmq"]
    assert_equal "dev", ShipTravel.find_by!(travel_guid: "rabbitmq-dev").rabbitmq_environment
  end

  test "create normalizes the rabbitmq parameter case and whitespace" do
    post "/api/travel?rabbitmq=#{CGI.escape('  DEV ')}",
      params: { ship_travel: travel_payload(travel_guid: "rabbitmq-messy") }, as: :json

    assert_response :success
    assert_equal "dev", response_json["rabbitmq"]
    assert_equal "dev", ShipTravel.find_by!(travel_guid: "rabbitmq-messy").rabbitmq_environment
  end

  test "create accepts rabbitmq inside the nested ship_travel body" do
    post "/api/travel",
      params: { ship_travel: travel_payload(travel_guid: "rabbitmq-nested", rabbitmq: "dev") }, as: :json

    assert_response :success
    assert_equal "dev", response_json["rabbitmq"]
    assert_equal "dev", ShipTravel.find_by!(travel_guid: "rabbitmq-nested").rabbitmq_environment
  end

  test "create rejects an unsupported rabbitmq environment without creating anything" do
    assert_no_difference(["ShipTravel.count", "UserShip.count", "User.count"]) do
      post "/api/travel?rabbitmq=staging",
        params: { ship_travel: travel_payload(travel_guid: "rabbitmq-staging") }, as: :json
    end

    assert_response :unprocessable_entity
    assert_equal "rabbitmq must be one of: prod, dev.", response_json["error"]
    assert_nil ShipTravel.find_by(travel_guid: "rabbitmq-staging")
  end

  test "a dev travel publishes its arrival to the development broker" do
    post "/api/travel?rabbitmq=dev",
      params: { ship_travel: travel_payload(travel_guid: "rabbitmq-dev-arrival") }, as: :json
    travel = ShipTravel.find_by!(travel_guid: "rabbitmq-dev-arrival")
    Tick.instance.update_columns(current_tick: travel.arrival_tick, sequence: travel.arrival_tick)

    recorder = FakeRabbitmq::ChannelRecorder.new
    RabbitmqConnection.stub(:channel_for, recorder.to_proc) do
      get "/api/location/#{travel.user_ship_id}"
      TravelArrivalDispatchJob.perform_now
    end

    assert_response :success
    assert_equal ["dev"], recorder.requested_environments
    assert_equal 1, recorder.publications_for("dev").size
    assert_empty recorder.publications_for("prod")
  end

  test "a prod travel publishes its arrival to the production broker" do
    post "/api/travel?rabbitmq=prod",
      params: { ship_travel: travel_payload(travel_guid: "rabbitmq-prod-arrival") }, as: :json
    travel = ShipTravel.find_by!(travel_guid: "rabbitmq-prod-arrival")
    Tick.instance.update_columns(current_tick: travel.arrival_tick, sequence: travel.arrival_tick)

    recorder = FakeRabbitmq::ChannelRecorder.new
    RabbitmqConnection.stub(:channel_for, recorder.to_proc) do
      get "/api/location/#{travel.user_ship_id}"
      TravelArrivalDispatchJob.perform_now
    end

    assert_response :success
    assert_equal ["prod"], recorder.requested_environments
    assert_empty recorder.publications_for("dev")
  end

  test "a later request cannot re-route an overdue arrival with its own rabbitmq parameter" do
    post "/api/travel?rabbitmq=dev",
      params: { ship_travel: travel_payload(travel_guid: "rabbitmq-overdue-dev") }, as: :json
    travel = ShipTravel.find_by!(travel_guid: "rabbitmq-overdue-dev")
    Tick.instance.update_columns(current_tick: travel.arrival_tick, sequence: travel.arrival_tick)

    # The next travel request for the same ship processes the overdue arrival
    # first. That arrival belongs to the dev travel, not to this request.
    recorder = FakeRabbitmq::ChannelRecorder.new
    RabbitmqConnection.stub(:channel_for, recorder.to_proc) do
      post "/api/travel?rabbitmq=prod", params: {
        ship_travel: travel_payload(
          travel_guid: "rabbitmq-overdue-followup",
          from_location: @to_location.name,
          to_location: @from_location.name
        )
      }, as: :json
      TravelArrivalDispatchJob.perform_now
    end

    assert_response :success
    assert_equal ["dev"], recorder.requested_environments
    assert_equal 1, recorder.publications_for("dev").size
    assert_empty recorder.publications_for("prod")
    assert_equal "prod", ShipTravel.find_by!(travel_guid: "rabbitmq-overdue-followup").rabbitmq_environment
  end

  test "interdicting and resuming a dev travel preserves its rabbitmq environment" do
    post "/api/travel?rabbitmq=dev",
      params: { ship_travel: travel_payload(travel_guid: "rabbitmq-interdict") }, as: :json
    travel = ShipTravel.find_by!(travel_guid: "rabbitmq-interdict")
    user_ship = travel.user_ship

    post "/api/user_ships/#{user_ship.guid}/interdict"
    assert_response :success
    assert_equal "dev", travel.reload.rabbitmq_environment

    post "/api/user_ships/#{user_ship.guid}/resume"
    assert_response :success
    assert_equal "dev", travel.reload.rabbitmq_environment

    Tick.instance.update_columns(current_tick: travel.reload.arrival_tick, sequence: travel.arrival_tick)
    recorder = FakeRabbitmq::ChannelRecorder.new
    RabbitmqConnection.stub(:channel_for, recorder.to_proc) do
      get "/api/location/#{user_ship.id}"
      TravelArrivalDispatchJob.perform_now
    end

    assert_equal ["dev"], recorder.requested_environments
  end

  test "concurrent prod and dev travels publish to their own brokers" do
    dev_ship_guid = "concurrent-dev-ship"
    prod_ship_guid = "concurrent-prod-ship"

    post "/api/travel?rabbitmq=dev", params: {
      ship_travel: travel_payload(travel_guid: "concurrent-dev", ship_guid: dev_ship_guid, player_guid: "concurrent-dev-player", player_name: "ConcurrentDev")
    }, as: :json
    assert_response :success

    post "/api/travel?rabbitmq=prod", params: {
      ship_travel: travel_payload(travel_guid: "concurrent-prod", ship_guid: prod_ship_guid, player_guid: "concurrent-prod-player", player_name: "ConcurrentProd")
    }, as: :json
    assert_response :success

    dev_travel = ShipTravel.find_by!(travel_guid: "concurrent-dev")
    prod_travel = ShipTravel.find_by!(travel_guid: "concurrent-prod")
    latest_arrival = [dev_travel.arrival_tick, prod_travel.arrival_tick].max
    Tick.instance.update_columns(current_tick: latest_arrival, sequence: latest_arrival)

    recorder = FakeRabbitmq::ChannelRecorder.new
    RabbitmqConnection.stub(:channel_for, recorder.to_proc) do
      ShipArrivalJob.perform_now
      TravelArrivalDispatchJob.perform_now
    end

    assert_equal %w[dev prod], recorder.requested_environments.sort
    assert_equal ["concurrent-dev"], recorder.publications_for("dev").map { |p| p[:message].split("|").last }
    assert_equal ["concurrent-prod"], recorder.publications_for("prod").map { |p| p[:message].split("|").last }
  end

  test "request replay after deletion returns completion receipt without creating another trip" do
    payload=travel_payload(travel_guid:'durable-api-replay')
    post '/api/travel',params:{ship_travel:payload},as: :json
    assert_response :success
    post '/api/travel',params:{ship_travel:payload},as: :json
    assert_response :success
    assert_equal true,response_json['request_replayed']
    assert_equal 1,ShipTravel.count
    travel=ShipTravel.sole
    ShipTravelArrivalProcessor.new(travel:travel,current_tick:travel.arrival_tick,notify:false).call
    post '/api/travel',params:{ship_travel:payload},as: :json
    assert_response :success
    assert_equal 'completed',response_json['lifecycle_status']
    assert_equal true,response_json['request_replayed']
    assert_empty ShipTravel.all
  end

  private

  def travel_payload(overrides = {})
    {
      travel_guid: "client-travel-guid",
      ship_guid: "ship-guid",
      ship_slug: @ship.slug,
      player_guid: "player-guid",
      player_name: "TestPilot",
      to_location: @to_location.name,
      from_location: @from_location.name,
      shard_uuid: @shard.channel_uuid
    }.merge(overrides)
  end

  def create_shubin_22_location
    Location.create!(
      name: "Shubin Mining Facility SM0-22",
      classification: "outpost",
      star_system_name: "Stanton",
      planet_name: "MicroTech"
    )
  end

  def create_gateway_locations
    [create_gateway('Stanton Gateway (Pyro)', 'Pyro'),
      create_gateway('Nyx Gateway (Pyro)', 'Pyro'),
      create_gateway('Nyx Gateway (Stanton)', 'Stanton')]
  end

  def create_gateway(name, star_system_name)
    entry = OrbitalState.catalog.resolve_alias(name, system: star_system_name)
    Location.create!(
      api_id: entry && entry['api_id'], parent_name: entry && entry['parent'],
      name: name,
      nickname: name,
      space_station_name: name,
      orbit_name: "#{name.sub(/\s*\([^)]*\)\s*\z/, "")} (#{star_system_name} system)",
      classification: "space_station",
      star_system_name: star_system_name,
      is_available: true,
      is_visible: true
    )
  end

  def create_existing_synced_ship_at(location, guid:)
    user = User.create!(
      username: "#{guid}-pilot",
      twitch_id: "#{guid}-player",
      uid: "#{guid}-player",
      user_type: "player"
    )
    shard_user = ShardUser.create!(user: user, shard: @shard, shard_name: @shard.name)

    UserShip.create!(
      user: user,
      ship: @ship,
      shard: @shard,
      shard_user: shard_user,
      shard_name: @shard.name,
      guid: guid,
      ship_slug: @ship.slug,
      location: location,
      total_scu: @ship.scu,
      used_scu: 0
    )
  end

  def create_cancel_user(uid: "cancel-player-guid", username: "CancelPilot")
    User.create!(
      username: username,
      twitch_id: "#{uid}-twitch",
      uid: uid,
      user_type: "player"
    )
  end

  def create_active_cancel_travel(user:, shard: @shard, ship_guid: "cancel-ship-guid", travel_guid: "cancel-travel-guid")
    shard_user = ShardUser.find_or_create_by!(user_id: user.id, shard_id: shard.id) do |su|
      su.shard_name = shard.name
      su.wallet_balance = 10_000
    end

    user_ship = UserShip.create!(
      user: user,
      ship: @ship,
      shard: shard,
      shard_user: shard_user,
      shard_name: shard.name,
      guid: ship_guid,
      ship_slug: @ship.slug,
      location: @from_location,
      total_scu: @ship.scu,
      used_scu: 0,
      status: "in_transit"
    )

    travel = ShipTravel.create!(
      user_ship: user_ship,
      from_location: @from_location,
      to_location: @to_location,
      travel_guid: travel_guid,
      departure_tick: 10,
      arrival_tick: 20,
      total_duration_ticks: 10,
      interdict_window_percent: 50
    )

    [user_ship, travel]
  end

  def create_located_player_and_ship(player_location:, ship_location:, status: "docked")
    player_guid = "located-player-#{SecureRandom.hex(3)}"
    user = User.create!(
      username: "LocatedPilot-#{SecureRandom.hex(3)}",
      twitch_id: player_guid,
      uid: player_guid,
      user_type: "player"
    )
    shard_user = ShardUser.create!(user: user, shard: @shard, shard_name: @shard.name)
    shard_user.update_current_location!(player_location)
    user_ship = UserShip.create!(
      user: user,
      ship: @ship,
      shard: @shard,
      shard_user: shard_user,
      shard_name: @shard.name,
      guid: "located-ship-#{SecureRandom.hex(3)}",
      ship_slug: @ship.slug,
      location_name: ship_location&.name,
      total_scu: @ship.scu,
      used_scu: 0,
      status: status
    )

    [shard_user, user_ship]
  end

  def arrive!(travel)
    Tick.instance.update_columns(current_tick: travel.arrival_tick, sequence: travel.arrival_tick)
    RabbitmqSender.stub(:send_arrival_event, nil) do
      ShipArrivalJob.perform_now
    end
  end

  def status_payload(user, user_ship, ship)
    {
      ship_guid: user_ship.guid,
      ship_model: ship.model,
      wallet_balance: 40_000,
      shard_uuid: @shard.channel_uuid,
      player_guid: user.uid,
      player_name: user.username,
      secret_guid: "test-secret"
    }
  end

  def cancel_payload(overrides = {})
    {
      player_guid: "cancel-player-guid",
      shard_uuid: @shard.channel_uuid
    }.merge(overrides)
  end

  def response_json
    JSON.parse(response.body)
  end
end
