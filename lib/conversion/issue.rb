# frozen_string_literal: true

require_relative "rule"

module Conversion
  # Immutable finding. Resolves file metadata through `reader` on demand.
  Issue = Data.define(:rule, :reader, :row, :field, :value) do
    ACTIONS = { replace: "replaced", skip: "skipped", abort: "aborted" }.freeze

    def behavior = rule.behavior
    def action   = ACTIONS.fetch(rule.behavior)
    def file     = reader ? reader.file_name : ""
    def output   = rule.output
    def message  = rule.message

    def formatted_message
      location = [file.empty? ? nil : file, row ? "line #{row}" : nil].compact.join(":")
      location.empty? ? "#{rule.name}: #{message}" : "#{location} [#{rule.name}] #{message}"
    end

    def to_h
      {
        "file" => file,
        "row" => row,
        "rule" => rule.name,
        "behavior" => behavior.to_s,
        "action" => action,
        "output" => output,
        "field" => field,
        "value" => value.to_s,
        "message" => message
      }
    end
  end
end
