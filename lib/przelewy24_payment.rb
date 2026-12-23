# frozen_string_literal: true

require "rails"
require "active_record/railtie"
require "active_job/railtie"
require "securerandom"
require "ipaddr"
require "zeitwerk"

loader = Zeitwerk::Loader.for_gem
loader.ignore("#{__dir__}/generators")
loader.ignore("#{__dir__}/przelewy24_payment/version.rb")
loader.ignore("#{__dir__}/przelewy24_payment/errors.rb")
loader.setup

require_relative "przelewy24_payment/version"
require_relative "przelewy24_payment/errors"

module Przelewy24Payment
  class << self
    def configuration
      @configuration ||= Configuration.new
    end

    def configure
      yield configuration
    end

    def client
      Client.new(configuration)
    end

    # Configuration of the account that owns `record`: whatever
    # config.configuration_for returns for it, or the global configuration when
    # the resolver is not set or returns nil. `record` is a Payment, a
    # Subscription, or the payable/owner passed to Payment.start! or
    # Subscription.start!.
    def configuration_for(record)
      resolver = configuration.configuration_for
      (resolver && record && resolver.call(record)) || configuration
    end

    def client_for(record)
      Client.new(configuration_for(record))
    end

    def reset_configuration!
      @configuration = Configuration.new
    end
  end
end

require "przelewy24_payment/engine"
