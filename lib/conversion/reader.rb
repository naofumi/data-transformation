# frozen_string_literal: true

require "csv"
require_relative "record"
require_relative "rule"
require_relative "issue"
require_relative "schema"
require_relative "lookup"

module Conversion
  # Reader contract (streaming intent):
  #
  #   reader.each { |record, issues| ... }   # yields one decoded row at a time
  #
  # Callers (Runner, validators, converters) must treat the source as an Enumerable
  # and must not require an Array. A Reader may still buffer internally today
  # (CsvReader loads the file with binread); that is an implementation detail.
  # Swap in a line-oriented Reader later without changing Runner or jobs.
  module Reader
    def each
      raise NotImplementedError, "#{self.class}#each"
    end

    def file_name
      raise NotImplementedError, "#{self.class}#file_name"
    end
  end

  # CSV Reader. Yields [Record, Array<Issue>] per data line.
  # Encoding errors replace bad bytes with GETA and report :replace issues.
  class CsvReader
    include Reader

    INVALID_ENCODING = Rule.new(
      name: "Input text valid in source encoding",
      behavior: :replace,
      message: "invalid byte sequence replaced with 〓"
    )

    DUPLICATE_KEY = Rule.new(
      name: "Lookup key unique",
      behavior: :abort,
      message: "duplicate key in lookup source"
    )

    EMPTY_CSV = Rule.new(
      name: "CSV header row present",
      behavior: :abort,
      message: "CSV file has no header row"
    )

    MALFORMED_CSV = Rule.new(
      name: "CSV syntax well-formed",
      behavior: :abort,
      message: "malformed CSV line"
    )

    attr_reader :path, :file_name, :schema, :encoding

    def initialize(path:, schema:, duplicate_key_rule: nil)
      @path = path.dup.freeze
      @file_name = File.basename(path).freeze
      @schema = schema
      @encoding = Encoding.find(schema.encoding)
      @duplicate_key_rule = duplicate_key_rule || DUPLICATE_KEY
    end

    # Streaming contract surface: Enumerable of [Record, Array<Issue>].
    def each
      return enum_for(:each) unless block_given?

      headers, header_issues, data_lines = read_raw_lines
      unless headers
        yield [nil, header_issues]
        return
      end

      data_lines.each_with_index do |bytes, index|
        line_no = index + 2
        text, decode_issues = decode_to_utf8(bytes, line_no)
        values, parse_issues = parse_csv_line(text, line_no)
        row_issues = decode_issues + parse_issues
        if values.nil?
          yield [nil, row_issues]
          return
        end

        fields = map_fields(headers, values)
        yield [Record.new(reader: self, line: line_no, fields: fields), row_issues]
      end
    end

    # Build a MemoryLookup keyed by schema.key. Still eager today; returns Lookup, not Hash.
    def load_lookup
      key = schema.key or raise ArgumentError, "schema.key is required to build a lookup"
      headers, header_issues, data_lines = read_raw_lines
      return [MemoryLookup.new, header_issues] unless headers

      issues = header_issues
      table = {}
      data_lines.each_with_index do |bytes, index|
        line_no = index + 2
        text, decode_issues = decode_to_utf8(bytes, line_no)
        values, parse_issues = parse_csv_line(text, line_no)
        issues += decode_issues + parse_issues
        return [MemoryLookup.new, issues] if values.nil?

        record = Record.new(reader: self, line: line_no, fields: map_fields(headers, values))
        code = record[key].to_s
        if table.key?(code)
          return [MemoryLookup.new, issues + [record.issue(@duplicate_key_rule, field: key, value: code)]]
        end

        table[code] = record
      end

      [MemoryLookup.new(table), issues]
    end

    private

    def map_fields(headers, values)
      if schema.columns.empty?
        headers.each_with_index.to_h { |name, col| [name, values[col]] }.freeze
      else
        schema.columns.each_with_index.to_h { |name, col|
          header_index = headers.index(name) || col
          [name, values[header_index]]
        }.freeze
      end
    end

    def read_raw_lines
      raw = File.binread(@path)
      lines = split_lines(raw)
      if lines.empty?
        return [nil, [Issue.new(rule: EMPTY_CSV, reader: self, row: 1, field: "", value: "")], []]
      end

      header_line, *data_lines = lines
      header_text, decode_issues = decode_to_utf8(header_line, 1)
      headers, parse_issues = parse_csv_line(header_text, 1)
      header_issues = decode_issues + parse_issues
      return [nil, header_issues, []] if headers.nil? || headers.empty?

      [headers.map(&:freeze).freeze, header_issues, data_lines]
    end

    def split_lines(raw)
      lines = raw.split(/\r?\n/n, -1)
      lines.pop if lines.last == "".b
      lines
    end

    def decode_to_utf8(bytes, line_no)
      bad_hex = []
      geta_in_source = GETA.encode(@encoding)
      scrubbed = bytes.dup.force_encoding(@encoding).scrub do |invalid|
        bad_hex << hex_bytes(invalid)
        geta_in_source
      end
      utf8 = if @encoding == Encoding::UTF_8
               scrubbed
             else
               scrubbed.encode(Encoding::UTF_8, fallback: lambda { |ch|
                 bad_hex << hex_bytes(ch.b)
                 GETA
               })
             end
      issues = bad_hex.map do |hex|
        Issue.new(rule: INVALID_ENCODING, reader: self, row: line_no, field: "", value: hex)
      end
      [utf8, issues]
    end

    def parse_csv_line(text, line_no)
      [CSV.parse_line(text) || [], []]
    rescue CSV::MalformedCSVError => e
      [nil, [Issue.new(rule: MALFORMED_CSV, reader: self, row: line_no, field: "", value: e.message)]]
    end

    def hex_bytes(binary)
      binary.bytes.map { |byte| format("%02X", byte) }.join(" ")
    end
  end
end
