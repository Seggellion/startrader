require "test_helper"

class TradeServiceTest < ActiveSupport::TestCase
  setup do
    StarBitizenRun.delete_all
    UserShipCargo.delete_all
    ShipTravel.delete_all
    ProductionFacility.delete_all
    UserShip.delete_all
    ShardUser.delete_all
    User.delete_all
    Commodity.delete_all
    Ship.delete_all
    Shard.delete_all
    Location.delete_all
    Setting.delete_all
    Setting.create!(key: "seconds_per_tick", value: "5", setting_type: "text")

    @shard = Shard.create!(name: "TestShard", region: "us", channel_uuid: "shard-guid")
    @user = User.create!(
      username: "TestPilot",
      twitch_id: "test-pilot-twitch",
      uid: "test-pilot-guid",
      user_type: "player"
    )
    @shard_user = ShardUser.create!(
      user: @user,
      shard_id: @shard.id,
      shard_name: @shard.name,
      wallet_balance: 10_000
    )
    @location = Location.create!(
      name: "Test Location",
      classification: "city",
      star_system_name: "Stanton"
    )
    @ship = Ship.create!(model: "Drake Cutter", slug: "drake-cutter", scu: 4, speed: 100)
    @user_ship = UserShip.create!(
      user: @user,
      ship: @ship,
      shard: @shard,
      shard_user: @shard_user,
      guid: "ship-guid",
      ship_slug: @ship.slug,
      location_name: @location.name,
      total_scu: @ship.scu,
      used_scu: 0
    )
    @terminal_buy_commodity = Commodity.create!(name: "Terminal Buys This", is_sellable: true)
    @terminal_sell_commodity = Commodity.create!(name: "Terminal Sells This", is_sellable: false)

    ProductionFacility.create!(
      facility_name: "Test Producer",
      location_name: @location.name,
      commodity_name: @terminal_buy_commodity.name,
      production_rate: 5,
      consumption_rate: 0,
      inventory: 1000,
      max_inventory: 2000,
      local_buy_price: 9.62,
      local_sell_price: nil,
      price_buy: 12.0,
      price_sell: 0.0,
      scu_buy: 10,
      status_buy: 7,
      status_sell: 0
    )
    ProductionFacility.create!(
      facility_name: "Test TDD",
      location_name: @location.name,
      commodity_name: @terminal_sell_commodity.name,
      terminal_name: "Test TDD",
      production_rate: 0,
      consumption_rate: 5,
      inventory: 0,
      max_inventory: 20,
      local_buy_price: nil,
      local_sell_price: 384.56,
      price_buy: 0.0,
      price_sell: 326.0,
      scu_buy: 0,
      scu_sell_stock: 0,
      status_buy: 0,
      status_sell: 1
    )
  end

  test "available and sellable commodity lists use opposite terminal trade directions" do
    buy_names = TradeService
      .list_available_commodities(username: @user.username, shard: @shard.name)
      .fetch(:commodities)
      .map { |commodity| commodity[:commodity_name] }
    sell_names = TradeService
      .list_sellable_commodities(username: @user.username, shard: @shard.name)
      .fetch(:commodities)
      .map { |commodity| commodity[:commodity_name] }

    assert_includes buy_names, "Terminal Buys This"
    refute_includes buy_names, "Terminal Sells This"
    assert_includes sell_names, "Terminal Sells This"
    refute_includes sell_names, "Terminal Buys This"
    assert_empty buy_names & sell_names
    refute @terminal_sell_commodity.is_sellable
  end

  test "status finds ship by guid and shard uuid" do
    response = TradeService.status(
      **status_payload(wallet_balance: 40_000)
    )

    assert_equal "success", response[:status]
    assert_equal 40_000, response[:wallet_balance]
    assert_equal @ship.model, response[:ship][:model]
    assert_equal @location.name, response[:ship][:location]
    assert_equal [], response[:cargo]
    assert_equal 40_000, @shard_user.reload.wallet_balance
  end

  test "status with location updates shard user current location" do
    new_location = Location.create!(
      name: "Area 18",
      classification: "city",
      star_system_name: "Stanton"
    )

    TradeService.status(**status_payload(location: new_location.name))

    assert_equal new_location.name, @shard_user.reload.current_location_name
    assert_equal new_location.id, @shard_user.last_location["id"]
  end

  test "status with location updates matching user ship location only" do
    new_location = Location.create!(
      name: "Area 18",
      classification: "city",
      star_system_name: "Stanton"
    )
    other_ship = Ship.create!(model: "MISC Hull A", slug: "misc-hull-a", scu: 64, speed: 80)
    other_user_ship = UserShip.create!(
      user: @user,
      ship: other_ship,
      shard: @shard,
      shard_user: @shard_user,
      guid: "other-ship-guid",
      ship_slug: other_ship.slug,
      location_name: @location.name,
      total_scu: other_ship.scu,
      used_scu: 0
    )

    TradeService.status(**status_payload(location: new_location.name))

    assert_equal new_location.name, @user_ship.reload.location_name
    assert_equal @location.name, other_user_ship.reload.location_name
  end

  test "status without location preserves existing location fields" do
    @shard_user.update_current_location!(@location)

    TradeService.status(**status_payload)

    assert_equal @location.name, @shard_user.reload.current_location_name
    assert_equal @location.name, @user_ship.reload.location_name
  end

  test "legacy status with location updates shard user and current ship" do
    new_location = Location.create!(
      name: "Area 18",
      classification: "city",
      star_system_name: "Stanton"
    )

    TradeService.status(
      username: @user.username,
      shard: @shard.channel_uuid,
      location: new_location.name
    )

    assert_equal new_location.name, @shard_user.reload.current_location_name
    assert_equal new_location.name, @user_ship.reload.location_name
  end

  # F-18 (M04): an unrecognized optional location degrades instead of aborting.
  test "status with unknown location keeps locations, applies the rest and warns" do
    @shard_user.update_current_location!(@location)

    result = TradeService.status(**status_payload(location: "Not A Real Place", wallet_balance: 54_321))

    assert_equal "success", result[:status]
    assert_equal "unresolved", result[:location_resolution]
    assert_equal ["location_unresolved"], result[:warnings].map { |w| w[:code] }
    assert_equal 54_321, @shard_user.reload.wallet_balance
    assert_equal @location.name, @shard_user.current_location_name
    assert_equal @location.name, @user_ship.reload.location_name
  end

  # F-18 (M04): the ship is still registered; it simply gets no location.
  test "status with unknown location registers the ship without inventing a location" do
    result = nil
    assert_difference("UserShip.count", 1) do
      result = TradeService.status(**status_payload(ship_guid: "new-ship-with-bad-location", location: "Not A Real Place"))
    end
    assert_equal "unresolved", result[:location_resolution]
    assert_nil UserShip.find_by!(guid: "new-ship-with-bad-location").location_name
  end

  test "status preserves shard user serialized data when updating location and wallet" do
    new_location = Location.create!(
      name: "Area 18",
      classification: "city",
      star_system_name: "Stanton"
    )
    @shard_user.update!(
      inventory: { "medpen" => 2 },
      currency: { "credits" => 10 },
      stats: { "runs" => 3 }
    )

    TradeService.status(**status_payload(location: new_location.name, wallet_balance: 55_000))

    @shard_user.reload
    assert_equal({ "medpen" => 2 }, @shard_user.inventory)
    assert_equal({ "credits" => 10 }, @shard_user.currency)
    assert_equal({ "runs" => 3 }, @shard_user.stats)
    assert_equal 55_000, @shard_user.wallet_balance
    assert_equal new_location.name, @shard_user.current_location_name
  end

  test "status reports active travel without raising transit validation" do
    Tick.delete_all
    Tick.create!(current_tick: 10, sequence: 1)
    destination = Location.create!(
      name: "Area 18",
      classification: "city",
      star_system_name: "Stanton"
    )
    @user_ship.update!(status: "in_transit")
    ShipTravel.create!(
      user_ship: @user_ship,
      from_location: @location,
      to_location: destination,
      travel_guid: "service-active-status-travel-guid",
      departure_tick: 5,
      arrival_tick: 20,
      total_duration_ticks: 15,
      interdict_window_percent: 15
    )

    assert_no_difference("ShipTravel.count") do
      response = TradeService.status(**status_payload(location: @location.name))

      assert_equal "success", response[:status]
      assert_equal "in_transit", response[:ship_status]
      assert_equal "Ship is currently in transit.", response[:message]
      assert_equal "service-active-status-travel-guid", response.dig(:travel, :travel_guid)
      assert_equal 10, response.dig(:travel, :remaining_ticks)
      refute_equal "Ship is already in transit.", response.dig(:ship, :unavailable_reason)
    end
  end

  test "status restores missing user ship shard associations" do
    @user_ship.update_columns(shard_id: nil, shard_user_id: nil)

    result = TradeService.status(**status_payload)

    assert_equal "success", result[:status]
    assert_equal @shard, @user_ship.reload.shard
    assert_equal @shard_user, @user_ship.shard_user
  end

  test "status preserves success response shape" do
    response = TradeService.status(
      **status_payload
    )

    # Additive keys: location_resolution and warnings (M04), server_time_at_unix (M05),
    # unavailable_code / interdicted / required_action (interdiction contract).
    assert_equal [:cargo, :location_resolution, :player_location, :server_time_at_unix, :ship, :ships, :status,
      :wallet_balance, :warnings], response.keys.sort
    assert_equal(
      [
        :arrival_at_unix,
        :arrival_tick,
        :available_at_player_location,
        :available_cargo_space,
        :current_tick,
        :from_location,
        :interdicted,
        :location,
        :model,
        :remaining_travel_seconds,
        :required_action,
        :time_remaining,
        :to_location,
        :total_scu,
        :travel_status,
        :unavailable_code,
        :unavailable_reason,
        :used_scu
      ],
      response[:ship].keys.sort
    )
  end

  test "status reports an interdicted ship as interdicted rather than in transit" do
    Tick.delete_all
    Tick.create!(current_tick: 10, sequence: 1)
    destination = Location.create!(
      name: "Area 18",
      classification: "city",
      star_system_name: "Stanton"
    )
    @user_ship.update!(status: "in_transit")
    travel = ShipTravel.create!(
      user_ship: @user_ship,
      from_location: @location,
      to_location: destination,
      travel_guid: "interdicted-status-guid",
      departure_tick: 5,
      arrival_tick: 20,
      total_duration_ticks: 15,
      interdict_window_percent: 15
    )
    # The real writer, so the saved pause satisfies ship_travels_arrival_state.
    travel.interdict!(10)

    assert travel.reload.is_paused?
    assert_equal 0, travel.arrival_tick, "interdiction stores the zero sentinel"
    assert_equal 10, travel.remaining_ticks_from_arrival
    assert_equal "interdicted", @user_ship.reload.status

    response = TradeService.status(**status_payload(location: @location.name))
    ship = response[:ship]

    # These two keys previously said in_transit, contradicting user_ships.status.
    assert_equal "interdicted", response[:ship_status]
    assert_match(/interdicted/i, response[:message])

    # Structured, so a client never has to parse the prose.
    assert_equal "interdicted", ship[:unavailable_code]
    assert_equal true, ship[:interdicted]
    assert_equal "resume_interdiction", ship[:required_action]
    assert_equal false, ship[:available_at_player_location]

    # Legacy key still reports 0 by decision Q6; the paused-aware key is the truth.
    assert_equal 0, ship[:time_remaining]
    assert_equal 10 * Tick.seconds_per_tick, ship[:remaining_travel_seconds]
    assert_nil ship[:arrival_at_unix]

    # Per-ship parity: a multi-ship player can see which ship is stopped.
    entry = response[:ships].find { |record| record[:guid] == @user_ship.guid }
    assert_equal "interdicted", entry[:unavailable_code]
    assert_equal true, entry[:interdicted]
    assert_equal "resume_interdiction", entry[:required_action]
    assert_equal "interdicted", entry[:travel_state]
    assert_equal 10 * Tick.seconds_per_tick, entry[:remaining_travel_seconds]
  end

  test "status leaves an ordinary in transit ship reported as in transit" do
    Tick.delete_all
    Tick.create!(current_tick: 10, sequence: 1)
    destination = Location.create!(
      name: "Area 18",
      classification: "city",
      star_system_name: "Stanton"
    )
    @user_ship.update!(status: "in_transit")
    ShipTravel.create!(
      user_ship: @user_ship,
      from_location: @location,
      to_location: destination,
      travel_guid: "active-not-interdicted-guid",
      departure_tick: 5,
      arrival_tick: 20,
      total_duration_ticks: 15,
      interdict_window_percent: 15
    )

    response = TradeService.status(**status_payload(location: @location.name))

    assert_equal "in_transit", response[:ship_status]
    assert_equal "Ship is currently in transit.", response[:message]
    assert_equal "in_transit", response[:ship][:unavailable_code]
    assert_equal false, response[:ship][:interdicted]
    assert_nil response[:ship][:required_action]

    entry = response[:ships].find { |record| record[:guid] == @user_ship.guid }
    assert_equal "scheduled", entry[:travel_state]
    assert_equal false, entry[:interdicted]
  end

  test "status defaults zero wallet balance to 15000" do
    @shard_user.update!(wallet_balance: 0)

    response = TradeService.status(**status_payload)

    assert_equal 15_000, response[:wallet_balance]
    assert_equal 15_000, @shard_user.reload.wallet_balance
  end

  test "status requires ship guid" do
    error = assert_raises(TradeService::ValidationError) do
      TradeService.status(**status_payload.except(:ship_guid))
    end

    assert_equal "ship_guid is required", error.message
  end

  test "status requires ship model for new payload" do
    error = assert_raises(TradeService::ValidationError) do
      TradeService.status(**status_payload.except(:ship_model))
    end

    assert_equal "ship_model is required", error.message
  end

  test "status legacy path validates username instead of raising no method error" do
    error = assert_raises(TradeService::ValidationError) do
      TradeService.status(username: nil, shard: nil, wallet_balance: 40_000)
    end

    assert_equal "username is required for legacy status", error.message
  end

  test "status requires shard uuid" do
    error = assert_raises(TradeService::ValidationError) do
      TradeService.status(**status_payload.except(:shard_uuid))
    end

    assert_equal "shard_uuid is required", error.message
  end

  # Decision Q3 (M04): status never creates shards; variants of a known UUID match.
  test "status refuses an unknown shard uuid and matches case variants" do
    assert_no_difference(["Shard.count", "ShardUser.count", "UserShip.count", "User.count"]) do
      error = assert_raises(ActiveRecord::RecordNotFound) do
        TradeService.status(**status_payload(shard_uuid: "unknown", ship_guid: "unknown-shard-ship"))
      end
      assert_match(/Shard not found/, error.message)
    end

    assert_no_difference("Shard.count") do
      result = TradeService.status(**status_payload(shard_uuid: "  #{@shard.channel_uuid.upcase} "))
      assert_equal "success", result[:status]
    end
  end

  test "status creates unknown ship with valid model and player guid" do
    result = TradeService.status(
      **status_payload(
        ship_guid: "new-status-ship-guid",
        ship_model: @ship.model.downcase,
        wallet_balance: 40_000
      )
    )

    user_ship = UserShip.find_by!(guid: "new-status-ship-guid")
    assert_equal "success", result[:status]
    assert_equal @ship.model, result[:ship][:model]
    assert_equal @ship, user_ship.ship
    assert_equal @user, user_ship.user
    assert_equal @shard, user_ship.shard
    assert_equal @shard_user, user_ship.shard_user
    assert_equal @ship.scu, user_ship.total_scu
    assert_equal 0, user_ship.used_scu
  end

  test "status trims ship model when creating unknown ship" do
    result = TradeService.status(
      **status_payload(
        ship_guid: "trimmed-status-ship-guid",
        ship_model: " #{@ship.model} "
      )
    )

    assert_equal "success", result[:status]
    assert_equal @ship.model, UserShip.find_by!(guid: "trimmed-status-ship-guid").ship.model
  end

  test "status creates unknown ship model when creating unknown ship" do
    assert_difference("Ship.count", 1) do
      result = TradeService.status(
        **status_payload(
          ship_guid: "unknown",
          ship_model: "Unknown Model"
        )
      )

      assert_equal "success", result[:status]
    end

    assert_equal "Unknown Model", Ship.find_by!(model: "Unknown Model").model
    assert_equal "Unknown Model", UserShip.find_by!(guid: "unknown").ship.model
  end

  test "status requires player guid for new payload" do
    error = assert_raises(TradeService::ValidationError) do
      TradeService.status(
        **status_payload(ship_guid: "new-status-ship-guid").except(:player_guid)
      )
    end

    assert_equal "player_guid is required", error.message
  end

  test "status requires player name for new payload" do
    error = assert_raises(TradeService::ValidationError) do
      TradeService.status(
        **status_payload(ship_guid: "new-status-ship-guid").except(:player_name)
      )
    end

    assert_equal "player_name is required", error.message
  end

  test "status updates username for existing player guid" do
    result = TradeService.status(
      **status_payload(player_name: "RenamedPilot")
    )

    assert_equal "success", result[:status]
    assert_equal "RenamedPilot", @user.reload.username
  end

  test "status creates unknown user and shard user from player guid" do
    result = TradeService.status(
      **status_payload(
        ship_guid: "new-player-status-ship-guid",
        player_guid: "new-player-guid",
        player_name: "NewPilot"
      )
    )

    user = User.find_by!(twitch_id: "new-player-guid")
    shard_user = ShardUser.find_by!(user: user, shard_id: @shard.id)
    user_ship = UserShip.find_by!(guid: "new-player-status-ship-guid")
    assert_equal "success", result[:status]
    assert_equal "NewPilot", user.username
    assert_equal "new-player-guid", user.uid
    assert_equal @shard.name, shard_user.shard_name
    assert_equal user, user_ship.user
    assert_equal shard_user, user_ship.shard_user
  end

  test "status treats same player name with different player guid as different user" do
    result = TradeService.status(
      **status_payload(
        ship_guid: "same-name-new-player-ship-guid",
        player_guid: "different-player-guid",
        player_name: @user.username
      )
    )

    # F-05 (M04): usernames are unique case-insensitively (DB index), so the new
    # player cannot take the same name. They get a disambiguated name and a
    # warning; the original player is untouched.
    new_user = User.find_by!(twitch_id: "different-player-guid")
    assert_equal "success", result[:status]
    refute_equal @user.id, new_user.id
    assert_match(/\A#{Regexp.escape(@user.username)}-[A-Za-z0-9]+\z/, new_user.username)
    assert_equal ["username_conflict"], result[:warnings].map { |w| w[:code] }
    assert_equal "TestPilot", @user.reload.username
  end

  test "status keeps an existing player's name when a rename collides with another account (F-05)" do
    User.create!(username: "Collider", twitch_id: "collider-twitch", uid: "collider-uid", user_type: "player")
    result = TradeService.status(**status_payload(player_name: "COLLIDER", wallet_balance: 77_777))
    assert_equal "success", result[:status]
    assert_equal ["username_conflict"], result[:warnings].map { |w| w[:code] }
    assert_equal "TestPilot", @user.reload.username
    assert_equal 77_777, @shard_user.reload.wallet_balance
  end

  test "repeated status calls for same new ship guid do not create duplicates" do
    payload = status_payload(
      ship_guid: "repeat-status-ship-guid",
      ship_model: @ship.model
    )

    assert_difference("UserShip.count", 1) do
      TradeService.status(**payload)
      TradeService.status(**payload)
    end
  end

  test "repeated status calls for new status records are idempotent" do
    # Decision Q3: the shard is registered by an administrator, not by status.
    Shard.create!(name: "Idempotent Shard", region: "us", channel_uuid: "idempotent-shard-guid")
    payload = status_payload(
      ship_guid: "idempotent-new-status-ship-guid",
      ship_model: "RSI Zeus CL",
      shard_uuid: "idempotent-shard-guid",
      player_guid: "idempotent-player-guid",
      player_name: "IdempotentPilot"
    )

    assert_difference("User.count", 1) do
      assert_no_difference("Shard.count") do
        assert_difference("ShardUser.count", 1) do
          assert_difference("Ship.count", 1) do
            assert_difference("UserShip.count", 1) do
              TradeService.status(**payload)
              TradeService.status(**payload)
            end
          end
        end
      end
    end
  end

  test "status overwrites ship from a different shard" do
    other_shard = Shard.create!(name: "OtherShard", region: "us", channel_uuid: "other-shard-guid")

    result = TradeService.status(**status_payload(shard_uuid: other_shard.channel_uuid))

    assert_equal "success", result[:status]
    assert_equal other_shard, @user_ship.reload.shard
    assert_equal ShardUser.find_by!(user: @user, shard_id: other_shard.id), @user_ship.shard_user
  end

  test "status overwrites ship from a different player" do
    other_user = User.create!(
      username: "OtherPilot",
      twitch_id: "other-player-guid",
      uid: "other-player-guid",
      user_type: "player"
    )
    other_shard_user = ShardUser.create!(user: other_user, shard_id: @shard.id, shard_name: @shard.name)

    result = TradeService.status(
      **status_payload(
        player_guid: other_user.twitch_id,
        player_name: other_user.username
      )
    )

    assert_equal "success", result[:status]
    assert_equal other_user, @user_ship.reload.user
    assert_equal other_shard_user, @user_ship.shard_user
  end

  test "status by shard uuid does not call shard_uuid on shard user" do
    assert_nothing_raised do
      TradeService.status(
        **status_payload(wallet_balance: 40_000)
      )
    end
  end

  test "status rejects non numeric wallet balance" do
    error = assert_raises(TradeService::ValidationError) do
      TradeService.status(
        **status_payload(wallet_balance: "not-money")
      )
    end

    assert_equal "wallet_balance must be numeric", error.message
  end

  test "available commodity list keeps message human-readable and data top-level" do
    response = TradeService.list_available_commodities(username: @user.username, shard: @shard.name)

    assert_equal "success", response[:status]
    assert_kind_of String, response[:message]
    assert_equal @location.name, response[:location]
    assert_kind_of Array, response[:commodities]
    refute_kind_of Hash, response[:message]
  end

  test "available commodity list resolves ship by guid without requiring shard user" do
    @shard_user.destroy!
    user_ship = UserShip.create!(
      user: @user,
      ship: @ship,
      shard: @shard,
      guid: "orphaned-listing-ship-guid",
      ship_slug: @ship.slug,
      location_name: @location.name,
      total_scu: @ship.scu,
      used_scu: 0
    )

    response = TradeService.list_available_commodities(
      username: @user.username,
      shard_uuid: @shard.channel_uuid,
      ship_guid: user_ship.guid,
      ship_slug: @ship.slug
    )

    assert_equal "success", response[:status]
    assert_equal @location.name, response[:location]
    assert_includes response[:commodities].map { |commodity| commodity[:commodity_name] }, @terminal_buy_commodity.name
  end

  test "available commodity list uses shard user current location without persisted ship" do
    @shard_user.update_current_location!(@location)
    @user_ship.destroy!

    response = TradeService.list_available_commodities(
      username: @user.username,
      shard_uuid: @shard.channel_uuid,
      ship_slug: @ship.slug
    )

    assert_equal "success", response[:status]
    assert_equal @location.name, response[:location]
    assert_includes response[:commodities].map { |commodity| commodity[:commodity_name] }, @terminal_buy_commodity.name
  end

  test "available commodity list can fall back to ship definition metadata" do
    @user_ship.destroy!

    response = TradeService.list_available_commodities(
      username: @user.username,
      shard_uuid: @shard.channel_uuid,
      ship_slug: @ship.slug
    )

    assert_equal "success", response[:status]
    assert_equal @location.name, response[:location]
    assert_includes response[:commodities].map { |commodity| commodity[:commodity_name] }, @terminal_buy_commodity.name
  end

  test "sellable commodity list keeps message human-readable and data top-level" do
    response = TradeService.list_sellable_commodities(username: @user.username, shard: @shard.name)

    assert_equal "success", response[:status]
    assert_kind_of String, response[:message]
    assert_equal @location.name, response[:location]
    assert_kind_of Array, response[:commodities]
    refute_kind_of Hash, response[:message]
  end

  test "available commodity empty list keeps data top-level" do
    ProductionFacility.delete_all

    response = TradeService.list_available_commodities(username: @user.username, shard: @shard.name)

    assert_equal "error", response[:status]
    assert_kind_of String, response[:message]
    assert_equal @location.name, response[:location]
    assert_equal [], response[:commodities]
    refute_kind_of Hash, response[:message]
  end

  test "sellable commodity empty list keeps data top-level" do
    ProductionFacility.delete_all

    response = TradeService.list_sellable_commodities(username: @user.username, shard: @shard.name)

    assert_equal "error", response[:status]
    assert_kind_of String, response[:message]
    assert_equal @location.name, response[:location]
    assert_equal [], response[:commodities]
    refute_kind_of Hash, response[:message]
  end

  test "sellable list comes from terminal sell-side fields without requiring stock or cargo" do
    commodities = TradeService
      .list_sellable_commodities(username: @user.username, shard: @shard.name)
      .fetch(:commodities)
    commodity = commodities.find { |item| item[:commodity_name] == "Terminal Sells This" }

    refute_nil commodity
    assert_equal 384.56, commodity[:sell_price].to_f
    assert_equal 0, commodity[:scu]
  end

  test "loading ticks preserve existing cargo loading balance" do
    assert_equal 50, TradeService.loading_ticks_for_scu(20)
  end

  test "loading time converts loading ticks to real seconds" do
    assert_equal 250, TradeService.loading_time_seconds_for_scu(20)

    Setting.find_by!(key: "seconds_per_tick").update!(value: "2")

    assert_equal 100, TradeService.loading_time_seconds_for_scu(20)
  end

  test "buy returns loading_time as real seconds" do
    result = TradeService.buy(
      username: @user.username,
      wallet_balance: @shard_user.wallet_balance,
      commodity_name: @terminal_buy_commodity.name,
      scu: 2,
      shard: @shard.name,
      ship_guid: @user_ship.guid,
      ship_slug: @ship.slug
    )

    assert_equal "success", result[:status]
    assert_equal 14, result[:loading_ticks]
    assert_equal 70, result[:loading_time]
    assert_kind_of Numeric, result[:loading_time]
  end

  test "listed commodity at child trade location can be bought from same ship" do
    crusader = Location.create!(
      name: "Crusader",
      classification: "planet",
      star_system_name: "Stanton"
    )
    orison = Location.create!(
      name: "Orison",
      classification: "city",
      star_system_name: "Stanton",
      parent_name: crusader.name,
      planet_name: crusader.name
    )
    waste = Commodity.create!(name: "Waste", is_sellable: true)
    waste_facility = ProductionFacility.create!(
      facility_name: "Orison Commodity Terminal",
      location_name: orison.name,
      commodity_name: waste.name,
      production_rate: 5,
      consumption_rate: 0,
      inventory: 100,
      max_inventory: 200,
      local_buy_price: 9.62,
      local_sell_price: nil,
      price_buy: 12.0,
      price_sell: 0.0,
      scu_buy: 10,
      status_buy: 7,
      status_sell: 0
    )
    @user_ship.update!(location_name: crusader.name, total_scu: 10, used_scu: 0)

    listed = TradeService.list_available_commodities(
      username: @user.username,
      shard: @shard.name,
      ship_guid: @user_ship.guid,
      ship_slug: @ship.slug
    )

    assert_equal "success", listed[:status]
    assert_equal orison.name, listed[:location]
    assert_includes listed[:commodities].map { |commodity| commodity[:commodity_name] }, waste.name

    result = TradeService.buy(
      username: @user.username,
      wallet_balance: @shard_user.wallet_balance,
      commodity_name: "waste",
      scu: "5",
      shard: @shard.name,
      ship_guid: @user_ship.guid,
      ship_slug: @ship.slug
    )

    assert_equal "success", result[:status]
    assert_includes result[:message], "at Orison"
    assert_equal 5, result[:scu]
    assert_equal 48.1, result[:total_capital]
    assert_equal 95, waste_facility.reload.inventory
    assert_equal 1, UserShipCargo.where(user_ship: @user_ship, commodity: waste, scu: 5).count
  end

  test "buy error uses child trade location when parent has no matching commodity facility" do
    crusader = Location.create!(
      name: "Crusader",
      classification: "planet",
      star_system_name: "Stanton"
    )
    orison = Location.create!(
      name: "Orison",
      classification: "city",
      star_system_name: "Stanton",
      parent_name: crusader.name,
      planet_name: crusader.name
    )
    waste = Commodity.create!(name: "Waste", is_sellable: true)
    agricium = Commodity.create!(name: "Agricium", is_sellable: true)
    ProductionFacility.create!(
      facility_name: "Orison Commodity Terminal",
      location_name: orison.name,
      commodity_name: waste.name,
      production_rate: 5,
      consumption_rate: 0,
      inventory: 100,
      max_inventory: 200,
      local_buy_price: 9.62,
      local_sell_price: nil,
      price_buy: 12.0,
      price_sell: 0.0,
      scu_buy: 10,
      status_buy: 7,
      status_sell: 0
    )
    @user_ship.update!(location_name: crusader.name, total_scu: 10, used_scu: 0)

    error = assert_raises(TradeService::InsufficientInventoryError) do
      TradeService.buy(
        username: @user.username,
        wallet_balance: @shard_user.wallet_balance,
        commodity_name: agricium.name,
        scu: "5",
        shard: @shard.name,
        ship_guid: @user_ship.guid,
        ship_slug: @ship.slug
      )
    end

    assert_equal "No matching facility found for Orison and Agricium.", error.message
  end

  test "shard UUID and legacy name resolve to the same sell listing after a rename" do
    @shard.update!(name: "Renamed shard")
    expected = TradeService.list_sellable_commodities(username: @user.username, shard: @shard.channel_uuid)
    assert_equal "success", expected[:status]
    assert_equal expected, TradeService.list_sellable_commodities(username: @user.username, shard: "renamed SHARD")
  end

  test "buy rejects an unknown shard without changing wallet or cargo" do
    before = @shard_user.wallet_balance
    assert_no_difference "UserShipCargo.count" do
      assert_raises(ActiveRecord::RecordNotFound) do
        TradeService.buy(username: @user.username, wallet_balance: 1, commodity_name: @terminal_buy_commodity.name,
                         scu: 1, shard: "missing-shard", ship_guid: @user_ship.guid, ship_slug: @ship.slug)
      end
    end
    assert_equal before, @shard_user.reload.wallet_balance
  end

  private

  def status_payload(overrides = {})
    {
      ship_guid: @user_ship.guid,
      ship_model: @ship.model,
      shard_uuid: @shard.channel_uuid,
      player_guid: @user.twitch_id,
      player_name: @user.username
    }.merge(overrides)
  end
end
