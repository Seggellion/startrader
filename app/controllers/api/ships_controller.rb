module Api
  class ShipsController < ApplicationController
    include SecretGuidAuth

    skip_before_action :verify_authenticity_token, only: [:dump_cargo, :deliver_ship]
    skip_before_action :authenticate_secret_guid!, only: [:index, :dump_cargo, :deliver_ship]

    # Kept verbatim, and kept as the prefix of the interdicted refusal, so a
    # client already matching this sentence keeps matching it (2026-11-30).
    DELIVERY_BLOCKED = 'Ship has an unfinished journey; it cannot be delivered until the journey ends.'.freeze
    DELIVERY_BLOCKED_INTERDICTED = 'The journey is interdicted and stays stopped until it is resumed.'.freeze

    # Renders public ship data in the specific legacy format
    def index
      @ships = Ship.where(is_spaceship:true, is_ground_vehicle:false)
        
        formatted_ships = @ships.map do |ship|
          {
            "shipname" => ship.name,
            # Grabs the first word (e.g., "Drake Interplanetary" -> "Drake")
            "manufacturer" => ship.company_name&.split(' ')&.first || "Unknown",
            "cargocapacity" => ship.scu.to_s,
            "requiresdocking" => ship.is_docking ? "true" : "false",
            "filename" => ship.ship_image_primary,
            "keel" => ship.length.to_s,
            "msrp" => ship.msrp.to_s,
            "qfuel" => ship.fuel_quantum.to_s,
            "hp" => (ship.hp || 45).to_s, # Provide fallback if HP is not yet seeded
            "category" => ship.is_spaceship ? "ship" : "vehicle",
            "isactive" => "1"
          }
        end

      render json: formatted_ships
    end

    def dump_cargo
      if params[:ship_guid].blank?
        render json: api_error_message('Missing ship_guid.'), status: :unprocessable_entity and return
      end

      if request.headers['X-Secret-Guid'].blank? && params[:secret_guid].blank?
        render json: api_error_message('Missing secret_guid.'), status: :unprocessable_entity and return
      end

      authenticate_secret_guid!
      return if performed?

      user_ship = UserShip.find_by(guid: params[:ship_guid])
      raise ActiveRecord::RecordNotFound, 'Ship not found.' unless user_ship

      result = UserShip.transaction do
        cargos = user_ship.user_ship_cargos.includes(:commodity).to_a
        message = build_jettison_message(cargos)

        cargos.each(&:destroy!)
        user_ship.recalculate_used_scu!

        api_success_message(message)
      end

      render json: result, status: :ok
    rescue StandardError => e
      render json: api_error_message(e.message), status: :unprocessable_entity
    end

    def deliver_ship
      if params[:ship_guid].blank?
        render json: api_error_message('Missing ship_guid.'), status: :unprocessable_entity and return
      end

      if params[:location].blank?
        render json: api_error_message('Missing location.'), status: :unprocessable_entity and return
      end

      if request.headers['X-Secret-Guid'].blank? && params[:secret_guid].blank?
        render json: api_error_message('Missing secret_guid.'), status: :unprocessable_entity and return
      end

      authenticate_secret_guid!
      return if performed?

      location = Location.find_by(name: params[:location])
      raise ActiveRecord::RecordNotFound, "Location not found: #{params[:location]}" unless location

      user_ship = UserShip.find_by(guid: params[:ship_guid])
      raise ActiveRecord::RecordNotFound, 'Ship not found.' unless user_ship

      # M03 (F-20): delivery is an explicit location change under the ship lock.
      # It never overrides an unfinished journey and does not move the player.
      result = TravelLifecycle.with_ship(user_ship) do
        unfinished = user_ship.ship_travels.where(completed_at_tick: nil).order(updated_at: :desc).first
        raise TravelLifecycle::Error.new(*delivery_refusal_for(unfinished)) if unfinished

        cargos = user_ship.user_ship_cargos.includes(:commodity).to_a
        message = build_delivery_message(location.name, cargos)

        LocationSync.ship!(user_ship, location, source: 'delivery')
        cargos.each(&:destroy!)
        user_ship.recalculate_used_scu!

        api_success_message(message)
      end

      render json: result, status: :ok
    rescue TravelLifecycle::Error => e
      # Preserves the lifecycle code, which the StandardError rescue below
      # discarded: until now every refusal here reached the caller as prose
      # only, so a bot could not tell "wait minutes" from "stuck until an
      # operator resumes it".
      render json: api_error_message(e.message, code: e.code), status: :unprocessable_entity
    rescue StandardError => e
      render json: api_error_message(e.message), status: :unprocessable_entity
    end

    def delete_all
      Ship.destroy_all
      redirect_to admin_ships_path, notice: 'All ships have been deleted successfully.'
    end

    private

    def build_jettison_message(cargos)
      return 'no cargo to jettison' if cargos.empty?

      cargo_summaries = cargo_summaries(cargos)

      "jettisoned #{to_sentence(cargo_summaries)}"
    end

    def build_delivery_message(location_name, cargos)
      if cargos.empty?
        return "delivered ship to #{location_name} with no cargo to remove"
      end

      "delivered ship to #{location_name} and removed #{to_sentence(cargo_summaries(cargos))}"
    end

    def cargo_summaries(cargos)
      cargos
        .group_by { |cargo| cargo.commodity&.name.presence || cargo.commodity_name.presence || 'cargo' }
        .map do |commodity_name, cargo_items|
          "#{cargo_items.sum(&:scu)} scu of #{commodity_name.downcase}"
        end
    end

    def to_sentence(items)
      case items.length
      when 1
        items.first
      when 2
        items.join(' and ')
      else
        "#{items[0...-1].join(', ')}, and #{items.last}"
      end
    end

    def api_success_message(message)
      { Status: 'success', Message: message, ErrorText: '' }
    end

    # ErrorCode and RequiredAction appear only when a code is known, so every
    # existing error payload stays byte-identical. ShipAvailability owns the
    # vocabulary, so the claim path and the status path name a stopped ship and
    # its resolution identically.
    def api_error_message(error_text, code: nil)
      payload = { Status: 'error', Message: '', ErrorText: error_text }
      return payload if code.blank?

      payload.merge(ErrorCode: code, RequiredAction: ShipAvailability.required_action_for(code))
    end

    # A claim is refused for any unfinished journey, but the two cases are not
    # alike. An in-transit ship ends its journey on its own within minutes; a
    # paused one never does, so "until the journey ends" is indefinite and only
    # a resume clears it. A player killed during the interdiction fight lands
    # here, which is how a stopped ship becomes an abandoned one.
    def delivery_refusal_for(unfinished)
      return [ShipAvailability::CODE_IN_TRANSIT, DELIVERY_BLOCKED] unless unfinished.is_paused?

      [ShipAvailability::CODE_INTERDICTED, "#{DELIVERY_BLOCKED} #{DELIVERY_BLOCKED_INTERDICTED}"]
    end

    def secret_guid_auth_error_response
      api_error_message('Unauthorized')
    end
  end
end
