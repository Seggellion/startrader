class ShardUser < ApplicationRecord
  belongs_to :user
  belongs_to :shard, optional: true

  # Old app writes are JSON strings inside JSON columns; cleanup writes native
  # objects. Read both without changing existing records or their write format.
  class JsonStoreCoder
    def self.load(value)
      value.is_a?(Hash) ? value : JSON.load(value)
    end

    def self.dump(value)
      JSON.dump(value)
    end
  end

  # Store inventory and currency as JSON
  store :inventory, coder: JsonStoreCoder
  store :currency, coder: JsonStoreCoder # ✅ Add missing store declaration
  store :stats, coder: JsonStoreCoder
  store :last_location, coder: JsonStoreCoder

  has_many :shard_user_skills, dependent: :delete_all
  has_many :user_ships, dependent: :destroy
  has_many :ships, through: :user_ships

  before_validation :sync_shard_name_from_shard
  before_save :initialize_serialized_fields # ✅ Runs before every save

  validates :user_id, uniqueness: { scope: :shard_id }

  validate :currency_not_nil
  validate :inventory_not_nil

  def self.credit_amount(value)
    return if value.nil?

    value.to_d.round(0, BigDecimal::ROUND_HALF_UP)
  end

  def initialize(attributes = {})
    super
    self.currency = {} if self.currency.nil?
    self.inventory = {} if self.inventory.nil?
    self.last_location = {} if last_location.nil?
  end

  def add_to_inventory(item, quantity)
    self.inventory[item] ||= 0
    self.inventory[item] += quantity
    save
  end

  def spend_currency(type, amount)
    self.currency[type] ||= 0
    if self.currency[type] >= amount
      self.currency[type] -= amount
      save
    else
      raise "Insufficient funds for #{type}"
    end
  end

  def wallet_balance=(value)
    super(self.class.credit_amount(value))
  end


  def update_credits(amount)
    new_balance = wallet_balance.to_d + amount.to_d

    update!(wallet_balance: new_balance)
  end

  def current_location_name
    location_payload = last_location || {}
    location_payload["name"].presence ||
      location_payload[:name].presence ||
      location_payload["location_name"].presence ||
      location_payload[:location_name].presence
  end

  def current_location
    Location.find_by(name: current_location_name) if current_location_name.present?
  end

  # Merges the named-location payload, preserving any other keys (including
  # legacy x/y/z). Records when and by which authority the location changed;
  # see LocationSync::SOURCES. Unchanged locations do not touch the markers.
  # force_markers stamps location_updated_at/location_source even when the name
  # is unchanged. A departure needs that: arrival reads location_source to tell
  # whether the pilot is still aboard (Q1-B), so every leg has to overwrite an
  # earlier client_status, including when the player is already at the origin.
  def update_current_location!(location, source: nil, force_markers: false)
    raise ArgumentError, "location is required" if location.blank?

    previous = last_location.is_a?(Hash) ? last_location.stringify_keys : {}
    payload = previous.dup
    payload["id"] = location.id
    payload["name"] = location.name
    payload["location_name"] = location.name
    payload["star_system_name"] = location.star_system_name
    payload["classification"] = location.classification

    attributes = { last_location: payload }
    if force_markers || previous["id"] != location.id || previous["name"] != location.name
      attributes[:location_updated_at] = Time.current
      attributes[:location_source] = source&.to_s
    end
    update!(attributes)
  end

  private

  def sync_shard_name_from_shard
    self.shard_name = shard.name if shard.present?
  end

  def initialize_serialized_fields
    self.inventory = {} if inventory.nil? # ✅ Fix: Use `=` instead of `||=`
    self.currency = {} if currency.nil? # ✅ Fix: Use `=` instead of `||=`
  end

  def currency_not_nil
    errors.add(:currency, "must not be nil") if currency.nil?
  end

  def inventory_not_nil
    errors.add(:inventory, "must not be nil") if inventory.nil?
  end
end
