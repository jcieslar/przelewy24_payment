# frozen_string_literal: true

module Przelewy24Payment
  # Include in any model that can be paid for (Order, Invoice, ...).
  module Payable
    extend ActiveSupport::Concern

    # A payable with a verified payment cannot be destroyed (raises
    # ActiveRecord::DeleteRestrictionError, as before). One that only has
    # pending, failed or expired attempts can: those attempts are destroyed with it.
    included do
      has_many :przelewy24_payments, as: :payable, class_name: "Przelewy24Payment::Payment", dependent: :destroy
      before_destroy :ensure_no_verified_przelewy24_payments, prepend: true
    end

    def przelewy24_paid?
      przelewy24_payments.verified.exists?
    end

    def latest_przelewy24_payment
      przelewy24_payments.order(:id).last
    end

    private

    def ensure_no_verified_przelewy24_payments
      raise ActiveRecord::DeleteRestrictionError, "przelewy24_payments" if przelewy24_paid?
    end
  end
end
