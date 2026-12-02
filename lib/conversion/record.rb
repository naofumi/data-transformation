# frozen_string_literal: true

require_relative "issue"

module Conversion
  GETA = "〓"

  # Format-agnostic row. Holds a shared reference to the Reader that produced it.
  Record = Data.define(:reader, :line, :fields) do
    def [](column)
      fields[column]
    end

    def file_name
      reader.file_name
    end

    def issue(rule, field: "", value: "")
      Issue.new(rule: rule, reader: reader, row: line, field: field, value: value)
    end
  end
end
