# frozen_string_literal: true

require "rails/generators"
require "rails/generators/active_record"

module Przelewy24Payment
  module Generators
    # Adds the columns introduced in 2.0.1 to tables created by an older install generator.
    class UpgradeGenerator < Rails::Generators::Base
      include Rails::Generators::Migration

      source_root File.expand_path("templates", __dir__)
      desc "Adds the Przelewy24Payment 2.0.1 columns (account per payment, subscription status_url)."

      def self.next_migration_number(dirname)
        ActiveRecord::Generators::Base.next_migration_number(dirname)
      end

      def copy_migration
        migration_template "add_przelewy24_accounts.rb.tt", "db/migrate/add_przelewy24_accounts.rb"
      end

      private

      def migration_version
        "[#{ActiveRecord::Migration.current_version}]"
      end
    end
  end
end
