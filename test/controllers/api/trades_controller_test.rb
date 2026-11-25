require "test_helper"

class Api::TradesControllerTest < ActionDispatch::IntegrationTest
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
    Setting.create!(key: "secret_guid", value: "test-secret", setting_type: "text")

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
    @commodity = Commodity.create!(name: "Terminal Buys This", is_sellable: true)
    @sell_commodity = Commodity.create!(name: "Terminal Sells This", is_sellable: false)
    @facility = ProductionFacility.create!(
      facility_name: "Test Producer",
      location_name: @location.name,
      commodity_name: @commodity.name,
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
    @sell_facility = ProductionFacility.create!(
      facility_name: "Test TDD",
      location_name: @location.name,
      commodity_name: @sell_commodity.name,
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

  test "buy without commodity name and scu lists commodities in standard response shape" do
    post "/api/buy", params: {
      trade: base_trade_payload.except(:commodity_name, :scu)
    }, as: :json

    assert_response :success
    assert_equal "success", response_json["status"]
    assert_kind_of String, response_json["message"]
    assert_equal @location.name, response_json["location"]
    assert_kind_of Array, response_json["commodities"]
    refute_empty response_json["commodities"]
    refute response_json.key?("total_capital")
    response_json["commodities"].each { |commodity| refute commodity.key?("total_capital") }
    refute_includes response_json["message"], "location"
    refute_includes response_json["message"], "commodities"
  end

  test "buy with valid commodity name and scu still performs purchase with standard response keys" do
    post "/api/buy", params: {
      trade: base_trade_payload
    }, as: :json

    assert_response :success
    assert_equal "success", response_json["status"]
    assert_kind_of String, response_json["message"]
    assert_includes response_json["message"], "Purchased 2 SCU of Terminal Buys This"
    assert_equal 70, response_json["loading_time"]
    assert_equal 14, response_json["loading_ticks"]
    assert_equal 19.24, response_json["capital"]
    assert_equal 19.24, response_json["total_capital"]
    assert_equal 2, @user_ship.reload.used_scu
    assert_equal 998, @facility.reload.inventory
    assert_equal 1, UserShipCargo.where(user_ship: @user_ship, commodity: @commodity, scu: 2).count
  end

  test "buy missing only commodity name returns validation error" do
    post "/api/buy", params: {
      trade: base_trade_payload.except(:commodity_name)
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal(
      { "status" => "error", "message" => "Missing commodity name for purchase." },
      response_json
    )
  end

  test "buy with commodity name and blank scu returns validation error" do
    post "/api/buy", params: {
      trade: base_trade_payload.merge(commodity_name: "5", scu: "")
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal(
      { "status" => "error", "message" => "Missing SCU amount for purchase." },
      response_json
    )
  end

  test "buy listing with blank commodity name and scu does not require persisted player ship" do
    @shard_user.update_current_location!(@location)
    @user_ship.destroy!

    post "/api/buy", params: {
      trade: base_trade_payload.except(:commodity_name, :scu, :ship_guid)
    }, as: :json

    assert_response :success
    assert_equal "success", response_json["status"]
    assert_equal @location.name, response_json["location"]
    assert_includes response_json["commodities"].map { |commodity| commodity["commodity_name"] }, @commodity.name
  end

  test "buy listing with only ship slug uses ship definition fallback" do
    @user_ship.destroy!

    post "/api/buy", params: {
      trade: base_trade_payload.except(:commodity_name, :scu, :ship_guid)
    }, as: :json

    assert_response :success
    assert_equal "success", response_json["status"]
    assert_equal @location.name, response_json["location"]
    assert_includes response_json["commodities"].map { |commodity| commodity["commodity_name"] }, @commodity.name
  end

  test "buy missing only scu returns validation error" do
    post "/api/buy", params: {
      trade: base_trade_payload.except(:scu)
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal(
      { "status" => "error", "message" => "Missing SCU amount for purchase." },
      response_json
    )
  end

  test "full purchase without shard ship returns structured ship error" do
    payload = base_trade_payload
    @shard_user.destroy!

    post "/api/buy", params: { trade: payload }, as: :json

    assert_response :unprocessable_entity
    assert_equal "error", response_json["status"]
    assert_equal "ship_not_found", response_json["error"]
    assert_equal "No ship found for user '#{@user.username}'.", response_json["message"]
    assert_equal @user.username, response_json["player_name"]
    assert_equal @shard.channel_uuid, response_json["shard_uuid"]
    assert_equal @ship.slug, response_json["ship_slug"]
    assert_equal "purchase", response_json["request_classification"]
  end

  test "buy missing player name returns missing required parameters" do
    post "/api/buy", params: {
      trade: base_trade_payload.except(:player_name)
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal(
      { "status" => "error", "message" => "Missing required parameters" },
      response_json
    )
  end

  test "buy missing shard uuid returns missing required parameters" do
    post "/api/buy", params: {
      trade: base_trade_payload.except(:shard_uuid)
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal(
      { "status" => "error", "message" => "Missing required parameters" },
      response_json
    )
  end

  test "sell without commodity name and scu lists terminal sell-side commodities in standard response shape" do
    post "/api/sell", params: {
      trade: base_trade_payload.except(:commodity_name, :scu)
    }, as: :json

    assert_response :success
    assert_equal "success", response_json["status"]
    assert_kind_of String, response_json["message"]
    assert_equal @location.name, response_json["location"]
    commodities = response_json["commodities"]
    assert_kind_of Array, commodities
    assert_equal 1, commodities.size
    assert_equal @sell_commodity.name, commodities.first["commodity_name"]
    assert_equal 384.56, commodities.first["sell_price"].to_f
    assert_equal 0, commodities.first["scu"]
    refute response_json.key?("total_capital")
    commodities.each { |commodity| refute commodity.key?("total_capital") }
    refute_includes response_json["message"], "location"
    refute_includes response_json["message"], "commodities"
  end

  test "buy and sell listings use different terminal market directions for the same location" do
    post "/api/buy", params: {
      trade: base_trade_payload.except(:commodity_name, :scu)
    }, as: :json

    assert_response :success
    buy_names = response_json["commodities"].map { |commodity| commodity["commodity_name"] }

    post "/api/sell", params: {
      trade: base_trade_payload.except(:commodity_name, :scu)
    }, as: :json

    assert_response :success
    sell_names = response_json["commodities"].map { |commodity| commodity["commodity_name"] }

    assert_includes buy_names, "Terminal Buys This"
    refute_includes buy_names, "Terminal Sells This"
    assert_includes sell_names, "Terminal Sells This"
    refute_includes sell_names, "Terminal Buys This"
    assert_empty buy_names & sell_names
  end

  test "blank sell delegates to sellable commodity listing" do
    called = false

    TradeService.stub(:list_available_commodities, ->(**) { raise "blank sell must not use buy listing" }) do
      TradeService.stub(:list_sellable_commodities, ->(username:, shard:) {
        called = true
        assert_equal @user.username, username
        assert_equal @shard.channel_uuid, shard
        {
          status: "success",
          message: "Commodities available to sell at #{@location.name}.",
          location: @location.name,
          commodities: []
        }
      }) do
        post "/api/sell", params: {
          trade: base_trade_payload.except(:commodity_name, :scu)
        }, as: :json
      end
    end

    assert_response :success
    assert called
  end

  test "sell missing only commodity name returns validation error" do
    post "/api/sell", params: {
      trade: base_trade_payload.except(:commodity_name)
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal(
      { "status" => "error", "message" => "Missing commodity name for sale." },
      response_json
    )
  end

  test "sell missing only scu returns validation error" do
    post "/api/sell", params: {
      trade: base_trade_payload.except(:scu)
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal(
      { "status" => "error", "message" => "Missing SCU amount for sale." },
      response_json
    )
  end

  test "sell with valid commodity name and scu still performs sale with standard response keys" do
    cargo = UserShipCargo.create!(user_ship: @user_ship, commodity: @sell_commodity, scu: 3)

    post "/api/sell", params: {
      trade: sell_trade_payload
    }, as: :json

    assert_response :success
    assert_equal "success", response_json["status"]
    assert_kind_of String, response_json["message"]
    assert_includes response_json["message"], "Sold 2 SCU of Terminal Sells This"
    assert_equal 769.12, response_json["profit"]
    assert_equal 769.12, response_json["total_capital"]
    assert_equal 1, cargo.reload.scu
    assert_equal 2, @sell_facility.reload.inventory
    assert_equal 10_769, @shard_user.reload.wallet_balance
  end

  test "sell persists shard user wallet balance above signed integer limit" do
    @user.update!(
      username: "Suddenfr0st",
      twitch_id: "127718239"
    )
    @shard.update!(
      name: "Seggellion",
      channel_uuid: "136591885"
    )
    @ship.update!(model: "Merchantman", slug: "merchantman", scu: 2880)
    @user_ship.update!(
      guid: "e0057e4c-28de-4df8-ba3f-8703e02f1d63",
      ship_slug: @ship.slug,
      total_scu: 2880
    )
    @shard_user.update!(
      shard_name: @shard.name,
      wallet_balance: 1_891_527_568
    )

    atlasium = Commodity.create!(name: "Atlasium", is_sellable: false)
    cargo = UserShipCargo.create!(
      user_ship: @user_ship,
      commodity: atlasium,
      scu: 1,
      buy_price: 12345.67,
      sell_price: 307_889_769.00
    )
    ProductionFacility.create!(
      facility_name: "Seggellion TDD",
      location_name: @location.name,
      commodity_name: atlasium.name,
      production_rate: 0,
      consumption_rate: 1,
      inventory: 0,
      max_inventory: 10,
      local_buy_price: nil,
      local_sell_price: nil,
      price_buy: 0.0,
      price_sell: 307_889_769.00,
      scu_buy: 0,
      scu_sell_stock: 0,
      status_buy: 0,
      status_sell: 1
    )
    run = StarBitizenRun.create!(
      user: @user,
      user_ship: @user_ship,
      user_ship_cargo: cargo,
      commodity: atlasium,
      commodity_name: atlasium.name,
      buy_location_name: @location.name,
      local_buy_price: 12345.67,
      local_sell_price: nil,
      profit: 0,
      scu: 1,
      shard: @shard.name
    )

    post "/api/sell", params: {
      trade: {
        wallet_balance: "1891527568",
        commodity_name: atlasium.name,
        scu: "1",
        ship_guid: @user_ship.guid,
        ship_slug: @ship.slug,
        player_name: @user.username,
        player_guid: @user.twitch_id,
        shard_name: @shard.name,
        shard_uuid: @shard.channel_uuid
      }
    }, as: :json

    assert_response :success
    assert_equal "success", response_json["status"]
    assert_equal 2_199_417_337, @shard_user.reload.wallet_balance

    run.reload
    assert_equal 307_889_769, run.profit
    assert_equal 12345.67.to_d, run.local_buy_price
    assert_equal 307_889_769.to_d, run.local_sell_price
  end

  test "sell missing player name returns missing required parameters" do
    post "/api/sell", params: {
      trade: base_trade_payload.except(:player_name)
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal(
      { "status" => "error", "message" => "Missing required parameters" },
      response_json
    )
  end

  test "sell missing shard uuid returns missing required parameters" do
    post "/api/sell", params: {
      trade: base_trade_payload.except(:shard_uuid)
    }, as: :json

    assert_response :unprocessable_entity
    assert_equal(
      { "status" => "error", "message" => "Missing required parameters" },
      response_json
    )
  end

  test "status accepts new authenticated payload and keeps response shape" do
    post "/api/status", params: base_status_payload, as: :json

    assert_response :success
    # Additive keys: location_resolution and warnings (M04), server_time_at_unix (M05).
    assert_equal ["cargo", "location_resolution", "player_location", "server_time_at_unix", "ship", "ships", "status",
      "wallet_balance", "warnings"], response_json.keys.sort
    assert_equal "success", response_json["status"]
    assert_equal 40_000, response_json["wallet_balance"]
    assert_equal(
      [
        "arrival_at_unix",
        "arrival_tick",
        "available_at_player_location",
        "available_cargo_space",
        "current_tick",
        "from_location",
        "interdicted",
        "location",
        "model",
        "remaining_travel_seconds",
        "required_action",
        "time_remaining",
        "to_location",
        "total_scu",
        "travel_status",
        "unavailable_code",
        "unavailable_reason",
        "used_scu"
      ],
      response_json["ship"].keys.sort
    )
    assert_equal @ship.model, response_json["ship"]["model"]
    assert_equal @location.name, response_json["ship"]["location"]
    assert_equal @location.name, response_json["player_location"]
    assert_equal true, response_json["ship"]["available_at_player_location"]
    assert_nil response_json["ship"]["unavailable_reason"]
    # An available ship carries the structured keys as explicit no-ops.
    assert_nil response_json["ship"]["unavailable_code"]
    assert_equal false, response_json["ship"]["interdicted"]
    assert_nil response_json["ship"]["required_action"]
    assert_equal [@user_ship.guid], response_json["ships"].map { |ship| ship["guid"] }
  end

  test "status updates username from player name for existing twitch id" do
    post "/api/status", params: base_status_payload.merge(player_name: "RenamedPilot"), as: :json

    assert_response :success
    assert_equal "RenamedPilot", @user.reload.username
  end

  test "status accepts new authenticated payload nested under trade" do
    post "/api/status", params: { trade: base_status_payload }, as: :json

    assert_response :success
    assert_equal "success", response_json["status"]
    assert_equal 40_000, response_json["wallet_balance"]
    assert_equal @ship.model, response_json["ship"]["model"]
    assert_equal @location.name, response_json["ship"]["location"]
  end

  test "status with top-level location updates shard user and matching ship" do
    new_location = Location.create!(
      name: "Area 18",
      classification: "city",
      star_system_name: "Stanton"
    )

    post "/api/status", params: base_status_payload.merge(location: new_location.name), as: :json

    assert_response :success
    assert_equal new_location.name, @shard_user.reload.current_location_name
    assert_equal new_location.name, @user_ship.reload.location_name
    assert_equal new_location.name, response_json["player_location"]
    assert_equal new_location.name, response_json["ship"]["location"]
  end

  test "status uses travel location matching for aliases whitespace and special characters" do
    dudley = Location.create!(
      name: "Dudley & Daughters",
      classification: "outpost",
      star_system_name: "Stanton"
    )
    makers_point = Location.create!(
      name: "Maker's Point",
      classification: "outpost",
      star_system_name: "Stanton"
    )
    shubin_22 = Location.create!(
      name: "Shubin Mining Facility SM0-22",
      classification: "outpost",
      star_system_name: "Stanton",
      planet_name: "MicroTech"
    )
    area18 = Location.create!(
      name: "Area18",
      classification: "city",
      star_system_name: "Stanton",
      has_trade_terminal: true
    )

    {
      "  dUdLeY & dAuGhTeRs  " => dudley,
      "  M\u00E1ker\u2019s Point  " => makers_point,
      "SM0-22" => shubin_22,
      "Shubin 22" => shubin_22,
      "Area18 TDD" => area18
    }.each do |input_name, expected_location|
      post "/api/status", params: base_status_payload.merge(location: input_name), as: :json

      assert_response :success, "expected status to resolve #{input_name.inspect}"
      assert_equal expected_location.name, @shard_user.reload.current_location_name
      assert_equal expected_location.name, @user_ship.reload.location_name
      assert_equal expected_location.name, response_json["player_location"]
      assert_equal expected_location.name, response_json.dig("ship", "location")
    end
  end

  test "status preserves the canonical resolver result for an unscoped ambiguous alias" do
    first_gateway = Location.create!(name: "Nyx Gateway (Pyro)", classification: "space_station", star_system_name: "Pyro")
    Location.create!(name: "Nyx Gateway (Stanton)", classification: "space_station", star_system_name: "Stanton")

    post "/api/status", params: base_status_payload.merge(location: "Nyx Gateway"), as: :json

    assert_response :success
    assert_equal first_gateway, LocationResolver.resolve("Nyx Gateway")
    assert_equal first_gateway.name, @shard_user.reload.current_location_name
    assert_equal first_gateway.name, @user_ship.reload.location_name
  end

  test "status with active travel returns clean in transit payload" do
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
      travel_guid: "active-status-travel-guid",
      departure_tick: 5,
      arrival_tick: 20,
      total_duration_ticks: 15,
      interdict_window_percent: 15
    )
    travel_attributes = travel.reload.attributes

    assert_no_difference("ShipTravel.count") do
      post "/api/status", params: base_status_payload.merge(location: @location.name), as: :json
    end

    assert_response :success
    assert_equal "success", response_json["status"]
    refute_equal "error", response_json["status"]
    refute_includes response.body, "Ship is already in transit."
    assert_equal "in_transit", response_json["ship_status"]
    assert_equal "Ship is currently in transit.", response_json["message"]
    assert_equal @user_ship.guid, response_json["ship_guid"]
    assert_equal @ship.model, response_json["ship_model"]
    assert_equal "active-status-travel-guid", response_json.dig("travel", "travel_guid")
    assert_equal @location.name, response_json.dig("travel", "from_location")
    assert_equal destination.name, response_json.dig("travel", "to_location")
    assert_equal 10, response_json.dig("travel", "current_tick")
    assert_equal 10, response_json.dig("travel", "remaining_ticks")
    assert_equal false, response_json.dig("travel", "is_paused")
    assert_equal travel_attributes, travel.reload.attributes
  end

  test "status over HTTP reports an interdicted ship as interdicted and names the resume action" do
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
      travel_guid: "http-interdicted-status-guid",
      departure_tick: 5,
      arrival_tick: 20,
      total_duration_ticks: 15,
      interdict_window_percent: 15
    )
    travel.interdict!(10)
    paused_attributes = travel.reload.attributes

    assert_no_difference("ShipTravel.count") do
      post "/api/status", params: base_status_payload.merge(location: @location.name), as: :json
    end

    assert_response :success
    assert_equal "success", response_json["status"]

    # The prominent keys agree with user_ships.status instead of contradicting it.
    assert_equal "interdicted", response_json["ship_status"]
    assert_match(/interdicted/i, response_json["message"])
    refute_equal "Ship is currently in transit.", response_json["message"]

    ship = response_json["ship"]
    assert_equal "interdicted", ship["unavailable_code"]
    assert_equal true, ship["interdicted"]
    assert_equal "resume_interdiction", ship["required_action"]
    assert_equal false, ship["available_at_player_location"]
    assert_equal "interdicted", ship["travel_status"]

    # Legacy zero retained (Q6) beside the paused-aware truth.
    assert_equal 0, ship["time_remaining"]
    assert_equal 10 * Tick.seconds_per_tick, ship["remaining_travel_seconds"]
    assert_nil ship["arrival_at_unix"]

    entry = response_json["ships"].find { |record| record["guid"] == @user_ship.guid }
    assert_equal "interdicted", entry["unavailable_code"]
    assert_equal true, entry["interdicted"]
    assert_equal "resume_interdiction", entry["required_action"]
    assert_equal "interdicted", entry["travel_state"]

    # Reporting only: status must not disturb the saved interdiction.
    assert_equal paused_attributes, travel.reload.attributes
    assert_equal "interdicted", @user_ship.reload.status
  end

  test "status with nested trade location updates shard user and matching ship" do
    new_location = Location.create!(
      name: "Area 18",
      classification: "city",
      star_system_name: "Stanton"
    )

    post "/api/status", params: { trade: base_status_payload.merge(location: new_location.name) }, as: :json

    assert_response :success
    assert_equal new_location.name, @shard_user.reload.current_location_name
    assert_equal new_location.name, @user_ship.reload.location_name
  end

  test "status without location preserves existing location fields" do
    @shard_user.update_current_location!(@location)

    post "/api/status", params: base_status_payload, as: :json

    assert_response :success
    assert_equal @location.name, @shard_user.reload.current_location_name
    assert_equal @location.name, @user_ship.reload.location_name
  end

  # F-18 (M04): HTTP 200 with an explicit warning; saved locations are kept.
  test "status with unknown location warns and preserves existing locations" do
    @shard_user.update_current_location!(@location)

    post "/api/status", params: base_status_payload.merge(location: "Not A Real Place"), as: :json

    assert_response :success
    assert_equal "success", response_json["status"]
    assert_equal "unresolved", response_json["location_resolution"]
    assert_equal "location_unresolved", response_json["warnings"].first["code"]
    assert_equal @location.name, @shard_user.reload.current_location_name
    assert_equal @location.name, @user_ship.reload.location_name
  end

  test "status location updates only ship matching ship_guid" do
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

    post "/api/status", params: base_status_payload.merge(location: new_location.name), as: :json

    assert_response :success
    assert_equal new_location.name, @user_ship.reload.location_name
    assert_equal @location.name, other_user_ship.reload.location_name
  end

  test "status uses username only as player name fallback for new payload" do
    post "/api/status",
      params: base_status_payload.except(:player_name).merge(username: @user.username),
      as: :json

    assert_response :success
    assert_equal "success", response_json["status"]
  end

  test "status still accepts legacy username and shard payload" do
    post "/api/status",
      params: {
        username: @user.username,
        shard: @shard.channel_uuid,
        secret_guid: "test-secret"
      },
      as: :json

    assert_response :success
    assert_equal "success", response_json["status"]
    assert_equal @ship.model, response_json["ship"]["model"]
  end

  test "status with legacy location updates shard user and current ship" do
    new_location = Location.create!(
      name: "Area 18",
      classification: "city",
      star_system_name: "Stanton"
    )

    post "/api/status",
      params: {
        username: @user.username,
        shard: @shard.channel_uuid,
        location: new_location.name,
        secret_guid: "test-secret"
      },
      as: :json

    assert_response :success
    assert_equal new_location.name, @shard_user.reload.current_location_name
    assert_equal new_location.name, @user_ship.reload.location_name
  end

  test "status rejects missing secret_guid" do
    post "/api/status", params: base_status_payload.except(:secret_guid), as: :json

    assert_response :unauthorized
    assert_equal({ "error" => "Unauthorized" }, response_json)
  end

  test "status rejects invalid secret_guid" do
    post "/api/status", params: base_status_payload.merge(secret_guid: "wrong"), as: :json

    assert_response :unauthorized
    assert_equal({ "error" => "Unauthorized" }, response_json)
  end

  test "status requires ship_guid" do
    post "/api/status", params: base_status_payload.except(:ship_guid), as: :json

    assert_response :bad_request
    assert_equal({ "status" => "error", "message" => "ship_guid is required" }, response_json)
  end

  test "status requires ship_model" do
    post "/api/status", params: base_status_payload.except(:ship_model), as: :json

    assert_response :bad_request
    assert_equal({ "status" => "error", "message" => "ship_model is required" }, response_json)
  end

  test "status requires shard_uuid" do
    post "/api/status", params: base_status_payload.except(:shard_uuid), as: :json

    assert_response :bad_request
    assert_equal({ "status" => "error", "message" => "shard_uuid is required" }, response_json)
  end

  test "status requires player_guid" do
    post "/api/status", params: base_status_payload.except(:player_guid), as: :json

    assert_response :bad_request
    assert_equal({ "status" => "error", "message" => "player_guid is required" }, response_json)
  end

  test "status requires player_name" do
    post "/api/status", params: base_status_payload.except(:player_name), as: :json

    assert_response :bad_request
    assert_equal({ "status" => "error", "message" => "player_name is required" }, response_json)
  end

  # Decision Q3 (M04): unknown shards are refused, as /api/travel does.
  test "status refuses an unknown shard_uuid" do
    assert_no_difference(["Shard.count", "ShardUser.count"]) do
      post "/api/status", params: base_status_payload.merge(shard_uuid: "unknown"), as: :json
    end

    assert_response :not_found
    assert_equal "error", response_json["status"]
    assert_match(/Shard not found/, response_json["message"])
  end

  test "status creates unknown ship model when creating ship" do
    assert_difference("Ship.count", 1) do
      post "/api/status", params: base_status_payload.merge(ship_guid: "new-status-ship-guid", ship_model: "Unknown Model"), as: :json
    end

    assert_response :success
    assert_equal "success", response_json["status"]
    assert_equal "Unknown Model", UserShip.find_by!(guid: "new-status-ship-guid").ship.model
  end

  # Q3: the second shard is admin-registered. Q4: a ship without travel history
  # may move to it, but the reassignment is reported.
  test "status creates unknown shard_user and reassigns existing ship" do
    other_shard = Shard.create!(name: "OtherRegisteredShard", region: "us", channel_uuid: "other-registered")
    post "/api/status", params: base_status_payload.merge(shard_uuid: "other-registered"), as: :json

    assert_response :success
    created_shard_user = ShardUser.find_by!(user: @user, shard_id: other_shard.id)
    assert_equal other_shard, @user_ship.reload.shard
    assert_equal created_shard_user, @user_ship.shard_user
    assert_includes response_json["warnings"].map { |w| w["code"] }, "ship_reparented"
  end

  test "status creates unknown ship with valid ship model" do
    new_guid = "new-status-ship-guid"

    assert_difference("UserShip.count", 1) do
      post "/api/status", params: base_status_payload.merge(ship_guid: new_guid), as: :json
    end

    assert_response :success
    created_ship = UserShip.find_by!(guid: new_guid)
    assert_equal @ship, created_ship.ship
    assert_equal @user, created_ship.user
    assert_equal @shard, created_ship.shard
    assert_equal @shard_user, created_ship.shard_user
    assert_equal "success", response_json["status"]
    assert_equal @ship.model, response_json["ship"]["model"]
  end

  test "status creates unknown user and shard user from player guid" do
    new_guid = "new-player-status-ship-guid"

    assert_difference("User.count", 1) do
      assert_difference("ShardUser.count", 1) do
        post "/api/status",
          params: base_status_payload.merge(
            ship_guid: new_guid,
            player_guid: "new-player-guid",
            player_name: "NewPilot"
          ),
          as: :json
      end
    end

    assert_response :success
    created_user = User.find_by!(twitch_id: "new-player-guid")
    created_shard_user = ShardUser.find_by!(user: created_user, shard_id: @shard.id)
    created_ship = UserShip.find_by!(guid: new_guid)
    assert_equal "NewPilot", created_user.username
    assert_equal "new-player-guid", created_user.uid
    assert_equal @shard.name, created_shard_user.shard_name
    assert_equal created_user, created_ship.user
    assert_equal created_shard_user, created_ship.shard_user
  end

  test "status creates unknown ship with case insensitive trimmed ship model" do
    new_guid = "case-insensitive-status-ship-guid"

    assert_difference("UserShip.count", 1) do
      post "/api/status", params: base_status_payload.merge(ship_guid: new_guid, ship_model: " #{@ship.model.downcase} "), as: :json
    end

    assert_response :success
    assert_equal @ship, UserShip.find_by!(guid: new_guid).ship
    assert_equal @ship.model, response_json["ship"]["model"]
  end

  test "status requires player name before creating unknown ship" do
    post "/api/status", params: base_status_payload.except(:player_name).merge(ship_guid: "new-status-ship-guid"), as: :json

    assert_response :bad_request
    assert_equal({ "status" => "error", "message" => "player_name is required" }, response_json)
  end

  test "status overwrites existing ship for different player" do
    other_user = User.create!(
      username: "OtherPilot",
      twitch_id: "other-player-guid",
      uid: "other-player-guid",
      user_type: "player"
    )
    ShardUser.create!(
      user: other_user,
      shard_id: @shard.id,
      shard_name: @shard.name,
      wallet_balance: 0
    )

    post "/api/status",
      params: base_status_payload.merge(player_guid: other_user.twitch_id, player_name: other_user.username),
      as: :json

    assert_response :success
    assert_equal other_user, @user_ship.reload.user
    assert_equal ShardUser.find_by!(user: other_user, shard_id: @shard.id), @user_ship.shard_user
  end

  test "status overwrites existing ship for different shard" do
    other_shard = Shard.create!(name: "OtherShard", region: "us", channel_uuid: "other-shard-guid")

    post "/api/status",
      params: base_status_payload.merge(shard_uuid: other_shard.channel_uuid),
      as: :json

    assert_response :success
    assert_equal other_shard, @user_ship.reload.shard
    assert_equal ShardUser.find_by!(user: @user, shard_id: other_shard.id), @user_ship.shard_user
  end

  test "repeated status calls with same ship guid do not create duplicate ships" do
    new_guid = "repeat-controller-status-ship-guid"

    assert_difference("UserShip.count", 1) do
      post "/api/status", params: base_status_payload.merge(ship_guid: new_guid), as: :json
      assert_response :success

      post "/api/status", params: base_status_payload.merge(ship_guid: new_guid), as: :json
      assert_response :success
    end
  end

  test "status updates wallet balance" do
    post "/api/status", params: base_status_payload.merge(wallet_balance: 60_000), as: :json

    assert_response :success
    assert_equal 60_000, @shard_user.reload.wallet_balance
    assert_equal 60_000, response_json["wallet_balance"]
  end

  test "status rejects non numeric wallet balance" do
    post "/api/status", params: base_status_payload.merge(wallet_balance: "not-money"), as: :json

    assert_response :bad_request
    assert_equal({ "status" => "error", "message" => "wallet_balance must be numeric" }, response_json)
  end

  private

  def base_trade_payload
    {
      player_name: @user.username,
      wallet_balance: 10_000,
      commodity_name: @commodity.name,
      scu: 2,
      shard_uuid: @shard.channel_uuid,
      shard_name: @shard.name,
      ship_guid: @user_ship.guid,
      ship_slug: @ship.slug
    }
  end

  def sell_trade_payload
    base_trade_payload.merge(commodity_name: @sell_commodity.name)
  end

  def base_status_payload
    {
      ship_guid: @user_ship.guid,
      ship_model: @ship.model,
      wallet_balance: 40_000,
      shard_uuid: @shard.channel_uuid,
      player_guid: @user.twitch_id,
      player_name: @user.username,
      secret_guid: "test-secret"
    }
  end

  def response_json
    JSON.parse(response.body)
  end
end
