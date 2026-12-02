# frozen_string_literal: true

module Conversion
  # Declared failure behavior for one check. Illegal behaviors are rejected at construction.
  Rule = Data.define(:name, :behavior, :output, :message) do
    BEHAVIORS = %i[replace skip abort].freeze

    def initialize(name:, behavior:, message:, output: "")
      unless BEHAVIORS.include?(behavior)
        raise ArgumentError, "unknown behavior #{behavior.inspect}; expected one of #{BEHAVIORS.inspect}"
      end

      super
    end
  end
end
