# frozen_string_literal: true

module Conversion
  # Narrow lookup surface for master/reference data.
  # Contract: callers use `#find` and `#select` (Enumerable-style), never assume Hash.
  # MemoryLookup is the in-process implementation; a DB-backed lookup can implement the same methods.
  module Lookup
    # @return [Object, nil] the record for `key`, or nil when absent
    def find(key)
      raise NotImplementedError, "#{self.class}#find"
    end

    # Yields each stored value (or returns an Enumerator). Same contract as Enumerable#select
    # when a block is given: returns the values for which the block is true.
    def select(&block)
      raise NotImplementedError, "#{self.class}#select"
    end
  end

  # Simple in-memory Lookup. Built once from a Reader for now; swappable later.
  class MemoryLookup
    include Lookup

    def initialize(entries = {})
      @entries = entries.transform_keys(&:to_s).freeze
    end

    def find(key)
      @entries[key.to_s]
    end

    def select(&block)
      return enum_for(:select) unless block_given?

      @entries.each_value.select(&block)
    end

    def each(&block)
      return enum_for(:each) unless block_given?

      @entries.each(&block)
    end

    def size
      @entries.size
    end
  end
end
