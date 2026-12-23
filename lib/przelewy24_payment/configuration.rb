# frozen_string_literal: true

module Przelewy24Payment
  class Configuration
    HOSTS = {
      sandbox: "https://sandbox.przelewy24.pl",
      production: "https://secure.przelewy24.pl"
    }.freeze

    ENV_KEYS = {
      merchant_id: "PRZELEWY24_MERCHANT_ID",
      pos_id: "PRZELEWY24_POS_ID",
      api_key: "PRZELEWY24_API_KEY",
      crc_key: "PRZELEWY24_CRC_KEY"
    }.freeze

    attr_writer :merchant_id, :pos_id, :api_key, :crc_key
    attr_accessor :default_country, :default_language, :url_options,
                  :open_timeout, :timeout, :logger, :allowed_ips,
                  :on_payment_verified, :on_payment_failed, :on_refund,
                  :max_failed_attempts, :retry_interval, :parent_controller,
                  :configuration_for
    attr_reader :environment

    # Configuration of one Przelewy24 account (e.g. a tenant's own shop) for
    # apps that use several accounts at once. Credentials are taken only from
    # the arguments, never from ENV, and a blank one raises ConfigurationError.
    # Every other setting (environment, url_options, allowed_ips, country,
    # language, timeouts, logger, subscription retries) is copied from `base`,
    # the global configuration by default. Callbacks, parent_controller and
    # configuration_for are global-only and always read from the global config.
    def self.for_account(merchant_id:, api_key:, crc_key:, pos_id: nil, base: Przelewy24Payment.configuration)
      missing = { merchant_id: merchant_id, api_key: api_key, crc_key: crc_key }.select { |_, value| value.blank? }.keys
      raise ConfigurationError, "Przelewy24 account is missing: #{missing.join(', ')}" if missing.any?

      config = new(env_fallback: false)
      config.merchant_id = merchant_id
      config.pos_id = pos_id
      config.api_key = api_key
      config.crc_key = crc_key
      begin
        config.merchant_id && config.pos_id
      rescue ArgumentError, TypeError
        raise ConfigurationError, "Przelewy24 merchant_id and pos_id must be numeric"
      end

      config.environment = base.environment
      config.default_country = base.default_country
      config.default_language = base.default_language
      config.url_options = base.url_options.dup
      config.allowed_ips = base.allowed_ips&.dup
      config.open_timeout = base.open_timeout
      config.timeout = base.timeout
      config.logger = base.logger
      config.max_failed_attempts = base.max_failed_attempts
      config.retry_interval = base.retry_interval
      config
    end

    def initialize(env_fallback: true)
      @env_fallback = env_fallback
      self.environment = env_fallback ? ENV.fetch("PRZELEWY24_ENVIRONMENT", "sandbox") : "sandbox"
      @default_country = "PL"
      @default_language = "pl"
      @url_options = {}
      @open_timeout = 5
      @timeout = 15
      @allowed_ips = nil
      @parent_controller = "ActionController::API"
      @max_failed_attempts = 3
      @retry_interval = 1.day
    end

    def environment=(value)
      value = value.to_s.to_sym
      unless HOSTS.key?(value)
        raise ConfigurationError, "environment must be one of #{HOSTS.keys.inspect}, got #{value.inspect}"
      end

      @environment = value
    end

    def sandbox? = environment == :sandbox
    def production? = environment == :production

    def merchant_id = Integer(fetch!(:merchant_id))
    def pos_id = Integer(value_for(:pos_id).presence || fetch!(:merchant_id))
    def api_key = fetch!(:api_key).to_s
    def crc_key = fetch!(:crc_key).to_s

    def host = HOSTS.fetch(environment)
    def api_url = "#{host}/api/v1"
    def gateway_url(token) = "#{host}/trnRequest/#{token}"

    def logger = @logger || (defined?(::Rails) ? ::Rails.logger : nil)

    # Raises ConfigurationError naming every missing credential at once.
    # Called lazily on first use, so asset precompilation and generators
    # work without credentials.
    def validate!
      missing = ENV_KEYS.keys.reject { |key| key == :pos_id || value_for(key).present? }
      return self if missing.empty?

      names = missing.map { |key| @env_fallback ? "#{key} (#{ENV_KEYS.fetch(key)})" : key.to_s }
      raise ConfigurationError, "Przelewy24Payment is missing: #{names.join(', ')}"
    end

    private

    def fetch!(key)
      value_for(key).presence || validate!.then { value_for(key) }
    end

    def value_for(key)
      value = instance_variable_get("@#{key}").presence
      return value unless @env_fallback

      value || ENV[ENV_KEYS.fetch(key)].presence
    end
  end
end
