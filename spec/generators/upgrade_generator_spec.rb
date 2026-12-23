# frozen_string_literal: true

require "spec_helper"
require "generators/przelewy24_payment/upgrade/upgrade_generator"
require "tmpdir"

RSpec.describe Przelewy24Payment::Generators::UpgradeGenerator do
  let(:destination) { Dir.mktmpdir }

  after { FileUtils.remove_entry(destination) }

  it "adds the 2.1 columns migration" do
    described_class.start([], destination_root: destination)
    migration = Dir["#{destination}/db/migrate/*_add_przelewy24_accounts.rb"].first
    content = File.read(migration)
    expect(content).to include("add_column :przelewy24_payments, :merchant_id, :bigint",
                               "add_column :przelewy24_payments, :new_payment_method, :string",
                               "add_column :przelewy24_subscriptions, :status_url, :string")
  end
end
