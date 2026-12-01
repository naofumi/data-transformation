# frozen_string_literal: true

require_relative "runner"

module ZenginConverter
  def self.run(payments_path:, accounts_path:, params:)
    Runner.new(payments_path:, accounts_path:, params:).call
  end
end
