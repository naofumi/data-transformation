# frozen_string_literal: true

require_relative "conversion"
require_relative "zengin/conversion"
require_relative "zengin/validator"
require_relative "zengin/renderers"
require_relative "zengin/runner"

# Job entry point and aliases onto the generic Conversion core.
module ZenginConverter
  GETA = Conversion::GETA
  Rule = Conversion::Rule
  Issue = Conversion::Issue
  Trace = Conversion::Trace
  Payment = Conversion::Record
  Account = Conversion::Record

  def self.run(payments_path:, accounts_path:, params:)
    Runner.new(payments_path:, accounts_path:, params:).call
  end
end
