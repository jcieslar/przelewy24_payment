# frozen_string_literal: true

require "spec_helper"

RSpec.describe "multiple Przelewy24 accounts" do
  let(:base) { "https://sandbox.przelewy24.pl/api/v1" }
  let(:json) { { "Content-Type" => "application/json" } }
  let(:school) { Przelewy24Payment::Configuration.for_account(merchant_id: 999, api_key: "school-key", crc_key: "school-crc") }
  let(:order) { Order.create! }

  def reply(data, status: 200) = { status: status, body: data.to_json, headers: json }

  before do
    account = school
    Przelewy24Payment.configuration.configuration_for = ->(_record) { account }
  end

  describe Przelewy24Payment::Configuration do
    around do |example|
      saved = ENV.to_h.slice("PRZELEWY24_API_KEY", "PRZELEWY24_ENVIRONMENT")
      ENV["PRZELEWY24_API_KEY"] = "env-key"
      ENV["PRZELEWY24_ENVIRONMENT"] = "sandbox"
      example.run
    ensure
      %w[PRZELEWY24_API_KEY PRZELEWY24_ENVIRONMENT].each { |key| saved[key] ? ENV[key] = saved[key] : ENV.delete(key) }
    end

    it "inherits non-credential settings from the global configuration" do
      global = Przelewy24Payment.configuration
      global.environment = :production
      global.allowed_ips = [ "1.2.3.4" ]
      global.timeout = 30
      global.retry_interval = 2.days

      config = described_class.for_account(merchant_id: "7", pos_id: "8", api_key: "k", crc_key: "c")
      expect(config).to have_attributes(environment: :production, url_options: global.url_options, allowed_ips: [ "1.2.3.4" ],
                                        timeout: 30, retry_interval: 2.days, merchant_id: 7, pos_id: 8, api_key: "k")
      expect(config.url_options).not_to equal(global.url_options)
    end

    it "never falls back to ENV for credentials" do
      expect { described_class.for_account(merchant_id: 7, api_key: "", crc_key: nil) }
        .to raise_error(Przelewy24Payment::ConfigurationError, "Przelewy24 account is missing: api_key, crc_key")

      config = described_class.for_account(merchant_id: 7, api_key: "k", crc_key: "c")
      config.api_key = nil
      expect { config.api_key }.to raise_error(Przelewy24Payment::ConfigurationError, /missing: api_key\z/)
    end

    it "rejects non-numeric ids" do
      expect { described_class.for_account(merchant_id: "abc", api_key: "k", crc_key: "c") }
        .to raise_error(Przelewy24Payment::ConfigurationError, /numeric/)
    end
  end

  describe "resolver" do
    it "falls back to the global configuration when it returns nil" do
      Przelewy24Payment.configuration.configuration_for = ->(_record) { nil }
      expect(Przelewy24Payment.configuration_for(order)).to equal(Przelewy24Payment.configuration)
    end

    it "registers with the payable's account and remembers it on the payment" do
      stub = stub_request(:post, "#{base}/transaction/register")
             .with(basic_auth: [ "999", "school-key" ]) { |req| JSON.parse(req.body)["merchantId"] == 999 }
             .to_return(reply({ data: { token: "TOK" } }))
      payment = Przelewy24Payment::Payment.start!(payable: order, amount: 10, currency: "PLN", email: "a@b.pl",
                                                  description: "Order", return_url: "https://shop.test")
      expect(stub).to have_been_requested
      expect(payment).to have_attributes(merchant_id: 999, pos_id: 999)
    end

    it "lets an explicit client win" do
      stub = stub_request(:post, "#{base}/transaction/register").with(basic_auth: [ "12345", "api-key" ])
                                                                 .to_return(reply({ data: { token: "TOK" } }))
      payment = Przelewy24Payment::Payment.start!(payable: order, amount: 10, currency: "PLN", email: "a@b.pl",
                                                  description: "Order", return_url: "https://shop.test",
                                                  client: Przelewy24Payment.client)
      expect(stub).to have_been_requested
      expect(payment.merchant_id).to eq(12_345)
    end

    it "builds the gateway url for the payment's account environment" do
      school.environment = :production
      payment = Przelewy24Payment::Payment.create!(payable: order, session_id: "S1", amount: 100, currency: "PLN", token: "T")
      expect(payment.redirect_url).to eq("https://secure.przelewy24.pl/trnRequest/T")
    end
  end

  describe "status webhook", type: :request do
    let!(:payment) { Przelewy24Payment::Payment.create!(payable: order, session_id: "SESS1", amount: 1000, currency: "PLN") }

    def deliver(payload) = post("/przelewy24/webhooks/status", params: payload, as: :json)

    it "verifies the signature and the transaction with the payment's account" do
      verify = stub_request(:put, "#{base}/transaction/verify").with(basic_auth: [ "999", "school-key" ])
                                                               .to_return(reply({ data: { status: "success" } }))
      deliver(Przelewy24Payment::TestHelpers.status_payload(payment))
      expect(response).to have_http_status(:ok)
      expect(verify).to have_been_requested
      expect(payment.reload).to be_verified
    end

    it "rejects a notification signed with another account's key" do
      deliver(Przelewy24Payment::TestHelpers.status_payload(payment, configuration: Przelewy24Payment.configuration))
      expect(response).to have_http_status(:unauthorized)
    end

    it "rejects a notification for another merchant even with a valid signature" do
      attrs = Przelewy24Payment::TestHelpers.status_payload(payment).except("sign").merge("merchantId" => 12_345)
      deliver(attrs.merge("sign" => Przelewy24Payment::Signature.notification(attrs, crc: "school-crc")))
      expect(response).to have_http_status(:unauthorized)
    end

    it "answers 200 and skips the callback when the payable is gone" do
      stub_request(:put, "#{base}/transaction/verify").to_return(reply({ data: { status: "success" } }))
      calls = []
      Przelewy24Payment.configuration.on_payment_verified = ->(p) { calls << p }
      payload = Przelewy24Payment::TestHelpers.status_payload(payment)
      Order.where(id: order.id).delete_all

      deliver(payload)
      expect(response).to have_http_status(:ok)
      expect(payment.reload).to have_attributes(status: "verified", notified_at: be_present)
      expect(calls).to be_empty
    end
  end

  describe "refund webhook", type: :request do
    it "verifies the signature with the payment's account" do
      payment = Przelewy24Payment::Payment.create!(payable: order, session_id: "S", amount: 1000, currency: "PLN")
      refund = Przelewy24Payment::Refund.create!(payment: payment, amount: 500, request_id: "r", refunds_uuid: "U1")
      attrs = { "orderId" => 9, "sessionId" => "S", "refundsUuid" => "U1", "merchantId" => 999,
                "amount" => 500, "currency" => "PLN", "status" => 0 }
      post "/przelewy24/webhooks/refund", params: attrs.merge("sign" => Przelewy24Payment::Signature.refund_notification(attrs, crc: "school-crc")), as: :json
      expect(response).to have_http_status(:ok)
      expect(refund.reload.status).to eq("completed")
    end
  end

  describe "subscriptions" do
    let(:subscription) do
      Przelewy24Payment::Subscription.create!(owner: order, payment_method: "card", amount: 2900, currency: "PLN", email: "a@b.pl",
                                              frequency: "1M", return_url: "https://shop.test", status: "active",
                                              method_ref: "OLDREF", next_charge_at: 1.hour.ago, status_url: "https://app.test/p24")
    end

    def settle(payment, order_id: 777)
      notification = Przelewy24Payment::Notification.new(
        Przelewy24Payment::TestHelpers.status_payload(payment, order_id: order_id), configuration: school
      )
      payment.settle!(notification)
    end

    it "charges due subscriptions with their own account and the stored status url" do
      register = stub_request(:post, "#{base}/transaction/register")
                 .with(basic_auth: [ "999", "school-key" ]) { |req| JSON.parse(req.body)["urlStatus"] == "https://app.test/p24" }
                 .to_return(reply({ data: { token: "T" } }))
      stub_request(:post, "#{base}/card/charge").with(basic_auth: [ "999", "school-key" ]).to_return(reply({ data: { orderId: 1 } }))
      subscription

      expect(Przelewy24Payment::Subscription.charge_due!).to eq(1)
      expect(register).to have_been_requested
      expect(subscription.przelewy24_payments.last).to have_attributes(merchant_id: 999, status: "pending")
    end

    it "refuses to charge a stored method through a different account" do
      subscription.update!(merchant_id: 12_345)
      expect(subscription.charge!).to be_nil
      expect(subscription.reload).to have_attributes(status: "past_due", failed_attempts: 1)
      expect(subscription.przelewy24_payments.last.status).to eq("failed")
    end

    context "when the owner has switched to another account" do
      let(:accounts) do
        { 999 => school, 777 => Przelewy24Payment::Configuration.for_account(merchant_id: 777, api_key: "new-key", crc_key: "new-crc") }
      end

      # Shaped like the README resolver: the record's own account, else the owner's current one (777).
      before do
        known = accounts
        Przelewy24Payment.configuration.configuration_for = ->(record) { known[record.try(:merchant_id) || 777] }
      end

      # Stubs one account only: a request to any other account raises.
      def stub_account(merchant_id, api_key)
        auth = [ merchant_id.to_s, api_key ]
        stub_request(:post, "#{base}/transaction/register").with(basic_auth: auth).to_return(reply({ data: { token: "T" } }))
        stub_request(:put, "#{base}/transaction/verify").with(basic_auth: auth).to_return(reply({ data: { status: "success" } }))
        stub_request(:get, "#{base}/card/info/777").with(basic_auth: auth).to_return(reply({ data: { refId: "REF#{merchant_id}" } }))
        stub_request(:post, "#{base}/card/charge").with(basic_auth: auth).to_return(reply({ data: { orderId: 1 } }))
      end

      { "an earlier account of the owner" => [ 999, "school-key" ], "the global account" => [ 12_345, "api-key" ] }
        .each do |name, (merchant_id, api_key)|
          it "charges renewals of a method stored on #{name} there" do
            stub_account(merchant_id, api_key)
            subscription.update!(merchant_id: merchant_id, pos_id: merchant_id)

            expect(subscription.charge!).to have_attributes(status: "pending", token: "T", merchant_id: merchant_id)
            expect(subscription.reload).to have_attributes(status: "active", failed_attempts: 0)
          end
        end

      it "keeps a payment method update, and the renewals after it, on the subscription's account" do
        stub_account(999, "school-key")
        subscription.update!(merchant_id: 999, pos_id: 999, status: "past_due", failed_attempts: 1)

        settle(subscription.update_payment_method!(payment_method: :card))
        expect(subscription.reload).to have_attributes(status: "active", method_ref: "REF999", merchant_id: 999)
        expect(subscription.charge!).to have_attributes(status: "pending", merchant_id: 999)
        expect(subscription.reload).to have_attributes(status: "active", failed_attempts: 0)
      end

      it "moves to another account with a payment method update registered there" do
        stub_account(777, "new-key")
        subscription.update!(merchant_id: 999, pos_id: 999)

        settle(subscription.update_payment_method!(payment_method: :card, client: Przelewy24Payment::Client.new(accounts[777])))
        expect(subscription.reload).to have_attributes(method_ref: "REF777", merchant_id: 777)
        expect(subscription.charge!).to have_attributes(status: "pending", merchant_id: 777)
      end
    end

    it "sends the first payment to the given status url and stores it" do
      register = stub_request(:post, "#{base}/transaction/register")
                 .with { |req| JSON.parse(req.body)["urlStatus"] == "https://app.test/p24" }
                 .to_return(reply({ data: { token: "T" } }))
      started = Przelewy24Payment::Subscription.start!(owner: order, payment_method: :card, amount: 29, currency: "PLN",
                                                       email: "a@b.pl", description: "Plan", frequency: "1M",
                                                       return_url: "https://shop.test", status_url: "https://app.test/p24")
      expect(register).to have_been_requested
      expect(started.status_url).to eq("https://app.test/p24")
    end

    it "records the account holding the card reference" do
      stub_request(:post, "#{base}/transaction/register").to_return(reply({ data: { token: "T" } }))
      stub_request(:put, "#{base}/transaction/verify").to_return(reply({ data: { status: "success" } }))
      stub_request(:get, "#{base}/card/info/777").with(basic_auth: [ "999", "school-key" ]).to_return(reply({ data: { refId: "REF" } }))
      started = Przelewy24Payment::Subscription.start!(owner: order, payment_method: :card, amount: 29, currency: "PLN",
                                                       email: "a@b.pl", description: "Plan", frequency: "1M",
                                                       return_url: "https://shop.test")
      settle(started.first_payment)
      expect(started.reload).to have_attributes(status: "active", method_ref: "REF", merchant_id: 999, pos_id: 999)
    end

    describe "#update_payment_method!" do
      before do
        stub_request(:post, "#{base}/transaction/register").to_return(reply({ data: { token: "NEW" } }))
        stub_request(:put, "#{base}/transaction/verify").to_return(reply({ data: { status: "success" } }))
      end

      it "switches a past-due card subscription to BLIK and reactivates it" do
        subscription.update!(status: "past_due", failed_attempts: 2)
        payment = subscription.update_payment_method!(payment_method: :blik, psu: { IP: "1.2.3.4", userAgent: "UA" })
        expect(payment).to have_attributes(status: "pending", amount: 2900, new_payment_method: "blik", token: "NEW")
        expect(subscription.reload).to have_attributes(payment_method: "card", method_ref: "OLDREF")

        settle(payment)
        expect(subscription.reload).to have_attributes(status: "active", payment_method: "blik", failed_attempts: 0,
                                                       method_ref: subscription.alias_value)
        expect(subscription.next_charge_at).to be_within(1.minute).of(1.month.from_now)
      end

      it "extends the current period of an active subscription and stores the new card" do
        stub_request(:get, "#{base}/card/info/777").to_return(reply({ data: { refId: "NEWREF" } }))
        period_end = 10.days.from_now
        subscription.update!(next_charge_at: period_end)

        settle(subscription.update_payment_method!(payment_method: :card))
        expect(subscription.reload).to have_attributes(method_ref: "NEWREF", status: "active")
        expect(subscription.next_charge_at).to be_within(1.second).of(period_end + 1.month)
      end

      it "does not count an abandoned or rejected attempt as a failure" do
        subscription.update!(status: "past_due", failed_attempts: 2)
        abandoned = subscription.update_payment_method!(payment_method: :card)
        abandoned.update_columns(created_at: 2.days.ago)
        Przelewy24Payment::Payment.expire_stale!

        stub_request(:put, "#{base}/transaction/verify").to_return(reply({ data: { status: "error" } }))
        settle(subscription.update_payment_method!(payment_method: :card))
        expect(subscription.reload).to have_attributes(status: "past_due", failed_attempts: 2, method_ref: "OLDREF")
      end

      it "refuses canceled subscriptions and renewals in flight" do
        Przelewy24Payment::Payment.create_for!(subscription)
        expect { subscription.update_payment_method!(payment_method: :card) }.to raise_error(Przelewy24Payment::Error, /in flight/)
        subscription.cancel!
        expect { subscription.update_payment_method!(payment_method: :card) }.to raise_error(Przelewy24Payment::Error, /canceled/)
      end
    end

    it "cancels even when the owner is already gone and settles an in-flight charge" do
      stub_request(:put, "#{base}/transaction/verify").to_return(reply({ data: { status: "success" } }))
      payment = Przelewy24Payment::Payment.create_for!(subscription)
      Order.where(id: order.id).delete_all

      expect(subscription.reload.cancel!).to be true
      expect(settle(payment)).to eq(:verified)
      expect(subscription.reload).to have_attributes(status: "canceled", method_ref: "OLDREF")
      expect(payment.business_owner).to be_nil
    end
  end

  describe "#business_owner" do
    it "is the payable, or the owner of a subscription" do
      subscription = Przelewy24Payment::Subscription.create!(owner: order, payment_method: "card", amount: 100, currency: "PLN",
                                                             email: "a@b.pl", frequency: "1M", return_url: "https://shop.test")
      direct = Przelewy24Payment::Payment.create!(payable: order, session_id: "A", amount: 100, currency: "PLN")
      renewal = Przelewy24Payment::Payment.create_for!(subscription)
      expect([ direct.business_owner, renewal.business_owner ]).to eq([ order, order ])
    end
  end

  describe "destroying a payable" do
    it "destroys unpaid attempts with it" do
      Przelewy24Payment::Payment.create!(payable: order, session_id: "A", amount: 100, currency: "PLN", status: "failed")
      Przelewy24Payment::Payment.create!(payable: order, session_id: "B", amount: 100, currency: "PLN")
      expect { order.destroy! }.to change(Przelewy24Payment::Payment, :count).by(-2)
    end

    it "is refused when a payment was verified" do
      Przelewy24Payment::Payment.create!(payable: order, session_id: "A", amount: 100, currency: "PLN", status: "verified")
      Przelewy24Payment::Payment.create!(payable: order, session_id: "B", amount: 100, currency: "PLN")
      expect { order.destroy }.to raise_error(ActiveRecord::DeleteRestrictionError)
      expect(Przelewy24Payment::Payment.count).to eq(2)
    end
  end

  describe "#reconcile!" do
    let(:payment) { Przelewy24Payment::Payment.create!(payable: order, session_id: "SESS1", amount: 1000, currency: "PLN") }
    let(:calls) { [] }

    before do
      list = calls
      Przelewy24Payment.configuration.on_payment_verified = ->(p) { list << p.id }
    end

    def stub_lookup(data, status: 200)
      stub_request(:get, "#{base}/transaction/by/sessionId/SESS1").with(basic_auth: [ "999", "school-key" ])
                                                                  .to_return(reply(data, status: status))
    end

    it "verifies a paid transaction and delivers the callback once" do
      stub_lookup({ data: { status: 1, orderId: 55, amount: 1000, currency: "PLN", paymentMethod: 154 } })
      verify = stub_request(:put, "#{base}/transaction/verify")
               .with(basic_auth: [ "999", "school-key" ]) { |req| JSON.parse(req.body)["orderId"] == 55 }
               .to_return(reply({ data: { status: "success" } }))

      expect(payment.reconcile!).to eq(:settled)
      expect(payment.reload).to have_attributes(status: "verified", p24_order_id: 55, method_id: 154, notified_at: be_present)
      expect(payment.reconcile!).to eq(:already_settled)
      expect(verify).to have_been_requested.once
      expect(calls).to eq([ payment.id ])
    end

    it "does not verify again a transaction Przelewy24 already verified" do
      stub_lookup({ data: { status: 2, orderId: 55, amount: 1000, currency: "PLN" } })
      expect(payment.reconcile!).to eq(:settled)
      expect(payment.reload).to be_verified
      expect(a_request(:put, "#{base}/transaction/verify")).not_to have_been_made
    end

    it "verifies a reportedly verified transaction whose amount does not match" do
      stub_lookup({ data: { status: 2, orderId: 55, amount: 999, currency: "PLN" } })
      verify = stub_request(:put, "#{base}/transaction/verify").to_return(reply({ data: { status: "error" } }))
      expect(payment.reconcile!).to eq(:failed)
      expect(verify).to have_been_requested
      expect(payment.reload).to be_failed
    end

    it "reports unpaid and unknown transactions" do
      stub_lookup({ data: { status: 0, orderId: 0 } })
      expect(payment.reconcile!).to eq(:not_paid)
      stub_lookup({ error: "not found" }, status: 404)
      expect(payment.reconcile!).to eq(:not_paid)
      expect(payment.reload).to be_pending
    end
  end
end
