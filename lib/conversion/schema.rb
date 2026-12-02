# frozen_string_literal: true

module Conversion
  # Declares how a Reader maps a wire row into Record#fields.
  # `key` is the lookup column when loading a MemoryLookup from this schema.
  Schema = Data.define(:columns, :encoding, :key) do
    def initialize(columns:, encoding:, key: nil)
      super(columns: columns.map(&:freeze).freeze, encoding: encoding.dup.freeze, key: key&.dup&.freeze)
    end
  end
end
