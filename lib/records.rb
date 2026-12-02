# frozen_string_literal: true

module ZenginConverter
  GETA = "〓"

  # Each rule declares its own failure behavior up front:
  #   :replace -> encoding error: replace bad bytes/chars with GETA (〓), report it, keep going
  #   :skip    -> validation error: report every error found, skip the affected line
  #   :abort   -> any other error: abort the entire conversion immediately
  Rule = Data.define(:name, :behavior, :output, :message) do
    BEHAVIORS = %i[replace skip abort].freeze

    def initialize(name:, behavior:, message:, output: "")
      unless BEHAVIORS.include?(behavior)
        raise ArgumentError, "unknown behavior #{behavior.inspect}; expected one of #{BEHAVIORS.inspect}"
      end

      super
    end
  end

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

  # Plain immutable data class emitted by InputReader for payments.csv.
  # Holds a shared reference to the `reader` that produced it.
  Payment = Data.define(:reader, :line, :fields) do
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

  # Plain immutable data class emitted by InputReader for accounts.csv.
  Account = Data.define(:reader, :line, :fields) do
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

  # Mapped output pair for one transfer; carries `reader` and `line` provenance from Payment.
  Transfer = Data.define(:reader, :line, :zengin, :journal) do
    def customer_code
      zengin["顧客コード"]
    end

    def file_name
      reader.file_name
    end

    def issue(rule, field: "", value: "")
      Issue.new(rule: rule, reader: reader, row: line, field: field, value: value)
    end
  end

  # Immutable run trace. Instances never mutate; the block-scoped context pointer does.
  #
  #   Trace.with(Trace.new) do
  #     Trace.record("rule", "evaluated", "passed")  # updates Thread.current
  #     Trace.current                                # latest Trace
  #   end
  class Trace
    COUNTS = { "evaluated" => 0, "matched" => 0, "passed" => 0, "failed" => 0 }.freeze
    THREAD_KEY = :zengin_converter_trace

    def self.with(trace = new)
      previous = Thread.current[THREAD_KEY]
      Thread.current[THREAD_KEY] = trace
      yield
    ensure
      Thread.current[THREAD_KEY] = previous
    end

    def self.current
      Thread.current[THREAD_KEY] or raise "no Trace context; wrap the call in Trace.with"
    end

    def self.record(name, *events)
      Thread.current[THREAD_KEY] = current.record(name, *events)
    end

    def self.to_h
      current.to_h
    end

    def initialize(counts = {}.freeze)
      @counts = counts
    end

    def record(name, *events)
      bucket = @counts.fetch(name, COUNTS).dup
      events.each { |event| bucket[event] += 1 }
      Trace.new(@counts.merge(name => bucket.freeze).freeze)
    end

    def to_h
      @counts.transform_values(&:dup)
    end
  end
end
