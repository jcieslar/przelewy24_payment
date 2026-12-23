# frozen_string_literal: true

module Przelewy24Payment
  # Przelewy24 has no subscription object: it only lets you charge a stored
  # BLIK alias or card reference without the customer present. This model keeps
  # the schedule on your side and drives those charges.
  #
  #   pending   -> first payment not confirmed yet
  #   active    -> charged every `frequency` while payments succeed
  #   past_due  -> last charge failed, retried every config.retry_interval
  #   canceled  -> no more charges (by you, or after too many failures)
  class Subscription < ApplicationRecord
    self.table_name = "przelewy24_subscriptions"

    STATUSES = %w[pending active past_due canceled].freeze
    METHODS = %w[blik card].freeze
    FREQUENCY = /\A([1-9]\d{0,2})([DWMY])\z/

    include Payable

    belongs_to :owner, polymorphic: true

    validates :payment_method, inclusion: { in: METHODS }
    validates :status, inclusion: { in: STATUSES }
    validates :frequency, format: { with: FREQUENCY }
    validates :amount, numericality: { only_integer: true, greater_than: 0 }
    validates :currency, :email, :return_url, presence: true

    scope :active, -> { where(status: "active") }
    scope :due, ->(at = Time.current) { where(status: %w[active past_due]).where(next_charge_at: ..at) }

    # Starts a subscription with its first payment, made with the customer
    # present. Redirect to the returned payment's redirect_url (card, or BLIK
    # through the gateway) or complete a BLIK code payment with
    # payment.charge_blik_code!(...) passing the same alias and `recurring`.
    #
    # For BLIK pass `recurring:` exactly as described in the Przelewy24 docs
    # (type O/M/A, frequency, limits). The feature must be enabled by Przelewy24.
    #
    # psu: { IP:, userAgent: } of the customer; Przelewy24 requires it for BLIK
    # and it is reused for later off-session charges.
    #
    # status_url: where Przelewy24 sends notifications for the first payment and
    # every renewal (stored on the subscription; needs the 2.1 columns). Defaults
    # to the engine webhook.
    # Without `client:` the account comes from config.configuration_for(owner).
    def self.start!(owner:, payment_method:, amount:, currency:, email:, description:, frequency:, return_url:,
                    psu: nil, recurring: nil, alias_value: nil, alias_label: nil, status_url: nil,
                    client: Przelewy24Payment.client_for(owner), **payment_options)
      is_blik = payment_method.to_s == "blik"
      attributes = { owner: owner, payment_method: payment_method.to_s, amount: Money.to_minor(amount),
                     currency: currency, email: email, description: description, frequency: frequency,
                     return_url: return_url, psu: psu, recurring: recurring,
                     alias_value: alias_value || (SecureRandom.uuid if is_blik),
                     alias_label: alias_label || description.to_s.ljust(5, ".").first(35) }
      attributes[:status_url] = status_url if status_url
      subscription = create!(attributes)
      payment_options[:additional] = { PSU: psu } if psu
      subscription.first_payment = Payment.start!(
        payable: subscription, amount: amount, currency: currency, email: email, description: description,
        return_url: return_url, status_url: status_url, client: client, **payment_options
      )
      subscription
    rescue StandardError
      subscription&.update_columns(status: "canceled", cancel_reason: "start_failed")
      raise
    end

    attr_accessor :first_payment

    # Charges the stored method for the next period. The result arrives through
    # the normal status webhook, which renews the subscription.
    # Returns the pending Payment, or nil when a charge is already in flight.
    # Without `client:` the account comes from config.configuration_for(payment).
    def charge!(client: nil)
      payment = with_lock do
        next if canceled? || method_ref.blank? || przelewy24_payments.pending.exists?

        Payment.create_for!(self)
      end
      return unless payment

      payment.register_and_charge!(client: client)
      payment
    rescue Error => e
      record_failure!(reason: e.message)
      nil
    end

    # Charges every due subscription, each through its own account
    # (config.configuration_for) unless `client:` is given. Run from a recurring job.
    def self.charge_due!(client: nil)
      due.find_each.count { |subscription| subscription.charge!(client: client) }
    end

    # Lets the customer replace the stored card or BLIK alias of an active or
    # past-due subscription, or switch between card and BLIK. Przelewy24 has no
    # zero-amount card verification, so this is a regular customer-present
    # payment of `amount`: it pays the overdue period of a past-due subscription,
    # or the next period of an active one (which then starts when the current
    # period ends). Complete it like the first payment: redirect to
    # payment.redirect_url, or call payment.charge_blik_code!.
    #
    # When it is verified, the new card reference or alias replaces the old one
    # (payment_method, method_ref) and the subscription becomes active. An
    # abandoned or rejected attempt keeps the old method and does not count as
    # a failed charge. `psu`, `recurring` and, for BLIK, a fresh alias_value are
    # stored right away (renewals keep using method_ref until verification).
    # A pending attempt blocks renewal charges until it settles or
    # Payment.expire_stale! closes it (ChargeDueSubscriptionsJob does that).
    # Returns the pending Payment. Needs the 2.1 columns.
    def update_payment_method!(payment_method:, return_url: self.return_url, psu: nil, recurring: nil,
                               client: Przelewy24Payment.client_for(self), **payment_options)
      method = payment_method.to_s
      raise ArgumentError, "payment_method must be one of #{METHODS.inspect}" unless METHODS.include?(method)
      unless Payment.column_names.include?("new_payment_method")
        raise ConfigurationError, "run `bin/rails generate przelewy24_payment:upgrade` to update payment methods"
      end

      payment = with_lock do
        raise Error, "cannot update the payment method of a #{status} subscription" unless status.in?(%w[active past_due])
        if przelewy24_payments.pending.any? { |pending| !pending.updates_payment_method? }
          raise Error, "a renewal charge is in flight, try again when it settles"
        end

        self.psu = psu if psu
        self.recurring = recurring if recurring
        self.alias_value = SecureRandom.uuid if method == "blik"
        save!
        Payment.create_for!(self).tap { |created| created.update!(new_payment_method: method) }
      end

      payment_options[:additional] = { PSU: self.psu } if self.psu
      payment.register_transaction!(client: client, email: email, description: description, return_url: return_url,
                                    status_url: try(:status_url).presence, **payment_options)
    end

    # Stops all future charges. Przelewy24 is not contacted. Safe to call from
    # the owner's before_destroy (it skips validations, so it also works when
    # the owner is already gone). A charge already in flight still settles:
    # if it is verified the payment stays verified and on_payment_verified runs,
    # but the subscription stays canceled; refund it or honor the period.
    def cancel!(reason: "canceled")
      return false if canceled?

      assign_attributes(status: "canceled", canceled_at: Time.current, cancel_reason: reason, next_charge_at: nil)
      save!(validate: false)
      Instrumentation.instrument("subscription_canceled", subscription: self)
      true
    end

    def canceled? = status == "canceled"
    def active? = status == "active"
    def amount_decimal = Money.from_minor(amount)

    # Called from Payment#settle! when a payment of this subscription is verified.
    # `client` is the account that registered the payment.
    def payment_verified!(payment, client: Przelewy24Payment.client_for(payment))
      return if canceled?

      first = pending?
      # A paid period that has not ended yet (early payment-method update) is extended, not restarted.
      period_start = active? && next_charge_at&.future? ? next_charge_at : Time.current
      if payment.updates_payment_method?
        self.payment_method = payment.new_payment_method
        self.method_ref = nil
      end
      store_method_ref(payment, client) if method_ref.blank?
      update!(status: "active", failed_attempts: 0, last_charged_at: Time.current,
              next_charge_at: advance(period_start))
      if payment.updates_payment_method?
        Instrumentation.instrument("subscription_payment_method_updated", subscription: self, payment: payment)
      end
      Instrumentation.instrument(first ? "subscription_activated" : "subscription_renewed",
                                 subscription: self, payment: payment)
    end

    # Called when a payment of this subscription failed or expired.
    def record_failure!(reason: nil)
      return if canceled?

      attempts = failed_attempts + 1
      if pending? || attempts >= Przelewy24Payment.configuration.max_failed_attempts
        return cancel!(reason: reason.presence || "payment_failed")
      end

      update!(status: "past_due", failed_attempts: attempts,
              next_charge_at: Przelewy24Payment.configuration.retry_interval.from_now)
      Instrumentation.instrument("subscription_past_due", subscription: self, reason: reason)
    end

    def pending? = status == "pending"

    private

    def advance(from)
      count, unit = FREQUENCY.match(frequency).captures
      count = count.to_i
      case unit
      when "D" then from + count.days
      when "W" then from + count.weeks
      when "M" then from + count.months
      when "Y" then from + count.years
      end
    end

    # Stores the card reference or BLIK alias, and the account it belongs to.
    def store_method_ref(payment, client)
      self.method_ref = payment_method == "card" ? client.cards.reference_for(payment.p24_order_id) : alias_value
      return unless has_attribute?(:merchant_id) && payment.has_attribute?(:merchant_id)

      self.merchant_id = payment.merchant_id
      self.pos_id = payment.pos_id
    end

    ActiveSupport.run_load_hooks(:przelewy24_payment_subscription, self)
  end
end
