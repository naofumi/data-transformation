# frozen_string_literal: true

require_relative "conversion"
require_relative "zengin/conversion"
require_relative "zengin/validator"
require_relative "zengin/renderers"
require_relative "zengin/runner"

# Zengin job entry point. Core types live under Conversion::.
module ZenginConverter
  def self.run(payments_path:, accounts_path:, params:)
    Runner.new(payments_path:, accounts_path:, params:).call
  end
end
