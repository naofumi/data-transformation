# frozen_string_literal: true

module Conversion
  # Immutable run trace. Instances never mutate; the block-scoped context pointer does.
  #
  #   Trace.with do
  #     Trace.record("rule", "evaluated", "passed")
  #     Trace.current
  #   end
  class Trace
    COUNTS = { "evaluated" => 0, "matched" => 0, "passed" => 0, "failed" => 0 }.freeze
    THREAD_KEY = :conversion_trace

    def self.with(trace = nil)
      previous = Thread.current[THREAD_KEY]
      Thread.current[THREAD_KEY] = trace || new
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
