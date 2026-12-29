# Changelog

## Unreleased

- The gem depends on the Rails frameworks it uses (`railties`, `actionpack`, `activerecord`, `activejob`,
  `activesupport`) instead of the whole `rails` meta-gem. Apps no longer pull in Action Cable, Action Mailbox,
  Action Mailer, Active Storage or Action Text through this gem.
- Development lockfile updated to patched versions (Rails 8.1.4.1, rack 3.2.9, nokogiri 1.20.0, loofah 2.25.3,
  rails-html-sanitizer 1.7.2, crass 1.0.10, addressable 2.10.0, sqlite3 2.12.0).

## 2.0.2

- Fix: a renewal payment (`Payment.create_for!`, used by `Subscription#charge!` and `.charge_due!`)
  starts with the subscription's `merchant_id` and `pos_id` (columns). A resolver that reads `record.merchant_id`
  now charges renewals on the account holding the card reference or BLIK alias. Before, it fell back to the
  owner's current account after the owner switched accounts, the renewal was refused, and the subscription
  was canceled after `max_failed_attempts`. A renewal resolved to a different merchant is still refused.
- README: the resolver example looks the account up among every account a tenant has used
  (`Przelewy24Account`), not only the current one. The README also shows how to move a subscription to another
  account with `update_payment_method!(client:)`.

## 2.0.1

Several Przelewy24 accounts in one app, and subscription maintenance.
Existing apps: run `bin/rails generate przelewy24_payment:upgrade && bin/rails db:migrate`.
Without the new columns everything works as in 2.0, except the features marked (columns) below.

- `Configuration.for_account(merchant_id:, api_key:, crc_key:, pos_id: nil, base:)` builds a per-account
  configuration: credentials only from the arguments (never ENV, blank raises `ConfigurationError`),
  every other setting copied from the global configuration.
- `config.configuration_for = ->(record) { ... }` resolves the account of a payment, subscription or
  payable (nil = global). Used by `Payment.start!`, `Subscription.start!`, `#charge!`, `.charge_due!`
  (and `ChargeDueSubscriptionsJob`), `#register_and_charge!`, `#charge_blik_code!`, `#charge_blik_alias!`,
  `#charge_card!`, `#settle!`, `#reconcile!`, `#redirect_url`, `Refund.request!`, card reference lookup on activation,
  and signature checks in both webhooks. An explicit `client:` still wins.
  Helpers: `Przelewy24Payment.configuration_for(record)`, `Przelewy24Payment.client_for(record)`.
- Payments remember the account that registered them: `merchant_id`, `pos_id` (columns);
  subscriptions remember the account holding the card reference / BLIK alias (columns); a renewal resolved to a
  different merchant is refused and counted as a failed charge.
- `Subscription.start!(status_url:)` stores a webhook URL used for the first payment and every renewal (columns).
- `Subscription#update_payment_method!(payment_method:, return_url:, psu:, recurring:, client:, **options)`:
  customer-present payment that replaces the card reference / BLIK alias of an active or past-due subscription
  (or switches card <-> BLIK) and reactivates it. New event `subscription_payment_method_updated` (columns).
- `Payment#reconcile!` settles a payment from `transaction/by/sessionId` when notifications were lost;
  returns `:settled`, `:failed`, `:already_settled` or `:not_paid`.
- `Payment#business_owner`: the payable, or the subscription's owner.
- Payables with only unpaid attempts can be destroyed (attempts are destroyed with them); a verified payment
  still raises `ActiveRecord::DeleteRestrictionError`.
- The status webhook answers 200 (and logs) when the payment's payable no longer exists instead of failing.
- `Subscription#cancel!` skips validations, so it works from an owner's `before_destroy` or after the owner is gone.
- When a payment of an `active` subscription is verified before `next_charge_at` (e.g. a payment-method update),
  the next period starts at `next_charge_at` instead of now. Renewals charged when due behave as before.
- `Payment#register_transaction!` registers an already created payment (used by `start!` and `update_payment_method!`).
- `Payment#payable` is required on create only (same "must exist" error), so orphaned payments can still be settled.
- Webhook signatures are checked after looking the payment/refund up, with that record's account.
- New `przelewy24_payment:upgrade` generator; the install generator creates the new columns.

## 2.0.0

Complete rewrite as a Rails engine.

- REST API v1 client (Faraday): `testAccess`, register, verify, by-session lookup, refunds, payment methods.
- `Payment` / `Refund` models, `Payable` concern, idempotent signed webhooks.
- Install generator, credentials/ENV configuration, ActiveSupport::Notifications events.
- BLIK (code, 1-click, aliases), card reference charges, `Subscription` model with scheduled charges, retries and cancellation.
- TLS verification always on; money handled as integer minor units.
