# frozen_string_literal: true

module Przelewy24Payment
  class Payment < ApplicationRecord
    self.table_name = "przelewy24_payments"

    # pending:  registered, waiting for the customer or for a notification
    # verified: confirmed by Przelewy24, money received
    # failed:   notification arrived but verification was rejected
    # expired:  abandoned attempt closed by .expire_stale!; a late notification
    #           can still settle it
    STATUSES = %w[pending verified failed expired].freeze

    # Przelewy24 transaction statuses returned by transaction/by/sessionId.
    P24_ADVANCE_PAYMENT = 1 # paid by the customer, waiting for verification
    P24_PAYMENT_MADE = 2    # paid and already verified

    # Required on create only: if the payable is removed without callbacks
    # (delete), a late notification can still settle and stamp the payment.
    belongs_to :payable, polymorphic: true, optional: true
    validates :payable, presence: { message: :required }, on: :create
    has_many :refunds, class_name: "Przelewy24Payment::Refund", dependent: :destroy

    validates :session_id, presence: true, uniqueness: true
    validates :amount, numericality: { only_integer: true, greater_than: 0 }
    validates :currency, presence: true
    validates :status, inclusion: { in: STATUSES }

    scope :pending, -> { where(status: "pending") }
    scope :verified, -> { where(status: "verified") }
    scope :stale, ->(older_than: 1.day) { pending.where(created_at: ...older_than.ago) }

    # Closes abandoned attempts (customer left the gateway, no notification came).
    # Safe to run from a recurring job; returns the number of closed payments.
    def self.expire_stale!(older_than: 1.day)
      stale(older_than: older_than).find_each.count(&:expire!)
    end

    # Builds the pending payment for the next period of a subscription. It starts
    # with the subscription's account (the one holding the stored card or alias),
    # so a resolver that reads record.merchant_id charges that account even after
    # the owner switched to another one.
    def self.create_for!(subscription)
      create!(payable: subscription, amount: subscription.amount, currency: subscription.currency,
              session_id: SecureRandom.alphanumeric(16).upcase) do |payment|
        payment.record_account(subscription) if subscription.try(:merchant_id)
      end
    end

    # Creates a payment with a fresh session id, registers it at Przelewy24
    # and returns it with a token. Each payment attempt gets its own record.
    # Raises AlreadyPaidError when the payable already has a verified payment,
    # so a retry can never charge the customer twice.
    # Without `client:` the account comes from config.configuration_for(payable).
    def self.start!(payable:, amount:, currency:, email:, description:, return_url:, status_url: nil,
                    client: Przelewy24Payment.client_for(payable), **extra)
      raise AlreadyPaidError, "#{payable.class} ##{payable.id} already has a verified payment" if payable.przelewy24_paid?

      payment = create!(payable: payable, amount: Money.to_minor(amount), currency: currency,
                        session_id: SecureRandom.alphanumeric(16).upcase)
      payment.register_transaction!(client: client, email: email, description: description,
                                    return_url: return_url, status_url: status_url, **extra)
    end

    # Registers this (persisted, token-less) payment at Przelewy24, remembers
    # the account and stores the token. Marks the payment failed and re-raises
    # on error. Returns self.
    def register_transaction!(client:, email:, description:, return_url:, status_url: nil, **extra)
      record_account(client.configuration)
      self.token = client.transactions.register(
        session_id: session_id, amount: amount, currency: currency, description: description, email: email,
        url_return: return_url, url_status: status_url || default_status_url, **extra
      )
      save!
      self
    rescue StandardError
      update_columns(status: "failed") if persisted?
      raise
    end

    def amount_decimal = Money.from_minor(amount)

    def subscription
      payable if payable.is_a?(Subscription)
    end

    # The business record this payment is for: the payable itself (e.g. your
    # Order), or the owner of a subscription. Nil when that record is gone.
    def business_owner
      subscription ? subscription.owner : payable
    end

    # True for a customer-present payment started by
    # Subscription#update_payment_method!.
    def updates_payment_method? = try(:new_payment_method).present?

    # Remembers the account of the payment (anything with merchant_id and pos_id:
    # the Configuration that registers it, or the subscription it renews), so the
    # resolver, webhooks and refunds pick the right keys. No-op until the 2.1
    # columns are migrated.
    def record_account(account)
      return unless has_attribute?(:merchant_id)

      self.merchant_id = account.merchant_id
      self.pos_id = account.pos_id
    end

    # Closes an abandoned attempt. For a subscription this counts as a failed charge.
    def expire!
      with_lock do
        next false unless status == "pending"

        update!(status: "expired")
        subscription&.record_failure!(reason: "payment_expired") unless updates_payment_method?
        true
      end
    end

    # BLIK level 0: charges the registered transaction with the customer's code.
    # For a subscription payment the alias and recurring settings default to the
    # ones stored on the subscription. The result arrives through the webhook.
    def charge_blik_code!(blik_code:, alias_value: nil, alias_label: nil, recurring: nil,
                          client: Przelewy24Payment.client_for(self))
      sub = subscription
      client.blik.charge_by_code(
        token: token, blik_code: blik_code,
        alias_value: alias_value || sub&.alias_value, alias_label: alias_label || sub&.alias_label,
        recurring: recurring || sub&.recurring
      )
    end

    # BLIK 1-click with a stored alias.
    def charge_blik_alias!(alias_value:, client: Przelewy24Payment.client_for(self))
      client.blik.charge_by_alias(token: token, alias_value: alias_value)
    end

    # Card charge by reference (registered with method_ref_id). Without 3-D Secure
    # it is off-session; with `three_ds: true` it returns { order_id:, redirect_url: }.
    def charge_card!(three_ds: false, client: Przelewy24Payment.client_for(self))
      three_ds ? client.cards.charge_with_3ds(token: token) : client.cards.charge(token: token)
    end

    # Registers and charges a subscription renewal without the customer.
    # Notifications go to the subscription's status_url, or the engine webhook.
    def register_and_charge!(client: nil)
      client ||= Przelewy24Payment.client_for(self)
      sub = subscription
      stored = sub.try(:merchant_id)
      if stored && stored != client.configuration.merchant_id
        raise Error, "the stored payment method belongs to merchant #{stored}, " \
                     "not #{client.configuration.merchant_id}; ask the customer to update it"
      end
      options = { method_ref_id: sub.method_ref }
      options[:additional] = { PSU: sub.psu } if sub.payment_method == "blik" && sub.psu
      record_account(client.configuration)
      self.token = client.transactions.register(
        session_id: session_id, amount: amount, currency: currency, description: sub.description,
        email: sub.email, url_return: sub.return_url, url_status: sub.try(:status_url).presence || default_status_url,
        **options
      )
      save!
      if sub.payment_method == "blik"
        charge_blik_alias!(alias_value: sub.method_ref, client: client)
      else
        charge_card!(client: client)
      end
    rescue StandardError
      update_columns(status: "failed") if persisted?
      raise
    end

    def redirect_url = token && Przelewy24Payment.configuration_for(self).gateway_url(token)
    def pending? = status == "pending"
    def expired? = status == "expired"
    def verified? = status == "verified"
    def failed? = status == "failed"

    def default_status_url
      Przelewy24Payment::Engine.routes.url_helpers.status_webhooks_url(
        **Przelewy24Payment.configuration.url_options
      )
    end

    # Verifies the notification with Przelewy24 exactly once: row lock + status
    # guard make duplicate deliveries harmless. Does not run callbacks, see
    # #deliver_callbacks!. Returns :verified, :failed or :duplicate.
    def settle!(notification, client: Przelewy24Payment.client_for(self))
      settle_transaction!(order_id: notification.order_id, method_id: notification.method_id,
                          payload: notification.attributes.except("sign"), client: client)
    end

    # Settles the payment from the Przelewy24 API when its notifications were
    # lost (e.g. an admin "check in Przelewy24" button). Looks the transaction
    # up by session id and, when it is paid, verifies it exactly like the status
    # webhook does (same row lock, so it is idempotent with a webhook arriving
    # at the same time) and delivers the callbacks. Returns:
    #   :settled          verified now, callbacks delivered
    #   :failed           Przelewy24 rejected the verification
    #   :already_settled  settled before (pending callbacks are delivered)
    #   :not_paid         Przelewy24 has no paid transaction for this session
    # Without `client:` the account comes from config.configuration_for(self).
    def reconcile!(client: nil)
      if settled?
        deliver_callbacks!
        return :already_settled
      end

      client ||= Przelewy24Payment.client_for(self)
      data = begin
        client.transactions.find_by_session_id(session_id)
      rescue NotFoundError
        return :not_paid
      end
      p24_status = data["status"].to_i
      return :not_paid unless p24_status.in?([ P24_ADVANCE_PAYMENT, P24_PAYMENT_MADE ]) && data["orderId"].present?

      result = settle_transaction!(
        order_id: Integer(data["orderId"]), method_id: data["paymentMethod"]&.then { |value| Integer(value) },
        payload: data, client: client, verified_by_p24: p24_status == P24_PAYMENT_MADE &&
                                                      Integer(data["amount"]) == amount && data["currency"] == currency
      )
      deliver_callbacks!
      { verified: :settled, failed: :failed, duplicate: :already_settled }.fetch(result)
    end

    def settled? = status.in?(%w[verified failed])

    # Runs the configured callback for a settled payment until it succeeds once.
    # The callback and the notified_at stamp share one transaction, so a raising
    # callback leaves the payment un-notified and the next webhook delivery
    # retries it. Callbacks therefore run at least once and must be idempotent
    # for side effects outside the database (mails, jobs).
    # Returns true when the callback ran, false when there was nothing to do.
    # A payment whose payable no longer exists is only logged and stamped.
    def deliver_callbacks!
      with_lock do
        next false unless settled? && notified_at.nil?

        config = Przelewy24Payment.configuration
        if payable.nil?
          config.logger&.warn("[Przelewy24] payment #{session_id} is #{status} but its payable " \
                              "#{payable_type} ##{payable_id} no longer exists; callback skipped")
          update!(notified_at: Time.current)
          next false
        end

        callback = verified? ? config.on_payment_verified : config.on_payment_failed
        callback&.call(self)
        update!(notified_at: Time.current)
        Instrumentation.instrument("payment_#{status}", payment: self)
        true
      end
    end

    private

    # Shared by #settle! and #reconcile!: verifies once under a row lock and
    # updates the subscription. `verified_by_p24` skips transaction/verify for
    # a transaction Przelewy24 already reports as verified.
    def settle_transaction!(order_id:, method_id:, payload:, client:, verified_by_p24: false)
      with_lock do
        next :duplicate unless status.in?(%w[pending expired])

        update!(p24_order_id: order_id, method_id: method_id, payload: payload)
        ok = verified_by_p24 || client.transactions.verify(session_id: session_id, order_id: order_id,
                                                          amount: amount, currency: currency)
        update!(status: ok ? "verified" : "failed", verified_at: (Time.current if ok))
        if ok
          subscription&.payment_verified!(self, client: client)
        elsif !updates_payment_method?
          subscription&.record_failure!(reason: "verification_failed")
        end
        ok ? :verified : :failed
      end
    end

    ActiveSupport.run_load_hooks(:przelewy24_payment_payment, self)
  end
end
