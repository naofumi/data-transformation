# frozen_string_literal: true

require "csv"
require "date"
require_relative "records"

module ZenginConverter
  # Input boundary: decodes raw CSV bytes into immutable Payment / Account Data objects.
  # Source metadata (file_name, path, encoding) lives once on the reader instance; emitted
  # records hold `reader: self` and resolve source metadata through it.
  class InputReader
    INVALID_ENCODING = Rule.new(
      name: "Input text valid in source encoding",
      behavior: :replace,
      message: "invalid byte sequence replaced with 〓"
    )

    DUPLICATE_ACCOUNT = Rule.new(
      name: "Account master Torikisaki code unique",
      behavior: :abort,
      message: "duplicate 取引先コード in the account master"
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

    attr_reader :path, :file_name, :encoding

    def initialize(path:, encoding:)
      @path = path.dup.freeze
      @file_name = File.basename(path).freeze
      @encoding = Encoding.find(encoding)
    end

    # Yields [Payment, Array<Issue>] per data line in file order.
    def each_payment
      return enum_for(:each_payment) unless block_given?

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

        fields = headers.each_with_index.to_h { |name, col| [name, values[col]] }.freeze
        yield [Payment.new(reader: self, line: line_no, fields: fields), row_issues]
      end
    end

    # Returns [Hash{code => Account}, Array<Issue>]. Stops immediately on an :abort issue.
    def read_accounts(key:)
      headers, header_issues, data_lines = read_raw_lines
      return [{}, header_issues] unless headers

      issues = header_issues
      table = {}
      data_lines.each_with_index do |bytes, index|
        line_no = index + 2
        text, decode_issues = decode_to_utf8(bytes, line_no)
        values, parse_issues = parse_csv_line(text, line_no)
        issues += decode_issues + parse_issues
        return [{}, issues] if values.nil?

        fields = headers.each_with_index.to_h { |name, col| [name, values[col]] }.freeze
        account = Account.new(reader: self, line: line_no, fields: fields)
        code = account[key].to_s
        if table.key?(code)
          return [{}, issues + [account.issue(DUPLICATE_ACCOUNT, field: key, value: code)]]
        end

        table[code] = account
      end

      [table.freeze, issues]
    end

    private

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

  # Output boundary: serializes surviving Transfer values into 120-byte Shift_JIS Zengin
  # records (header / data / trailer / end) and Windows-31J Journal CSV (with 〓 fallback).
  class OutputRenderer
    JOURNAL_COLUMNS = %w[日付 取引先コード 取引先名 支払金額 振込手数料 振込金額 摘要].freeze

    def render(transfers, params)
      [render_zengin(transfers, params), render_journal(transfers)]
    end

    def render_zengin(transfers, params)
      data = transfers.map { |transfer| render_data(transfer.zengin) }
      total = transfers.sum { |transfer| transfer.zengin["振込金額"] }
      render_header(params) + data.join.b + render_trailer(transfers.size, total) + render_end
    end

    def render_journal(transfers)
      csv = CSV.generate(row_sep: "\r\n") do |out|
        out << JOURNAL_COLUMNS
        transfers.each do |transfer|
          out << JOURNAL_COLUMNS.map { |column| transfer.journal[column].to_s }
        end
      end
      csv.encode("Windows-31J", fallback: ->(_char) { GETA })
    end

    private

    def render_header(params)
      date = Date.iso8601(params.fetch("transfer_date"))
      body = "".b
      body << "1".b
      body << "21".b
      body << "0".b
      body << sjis_pad(params.fetch("client_code"), 10)
      body << sjis_pad(params.fetch("client_name"), 40)
      body << date.strftime("%m%d").b
      body << sjis_pad(params.fetch("bank_code"), 4)
      body << sjis_pad(params.fetch("branch_code"), 3)
      body << sjis_pad(params.fetch("account_type"), 1)
      body << sjis_pad(params.fetch("account_number"), 7)
      pad_record(body)
    end

    def render_data(fields)
      body = "".b
      body << "2".b
      body << sjis_pad(fields["銀行コード"], 4)
      body << sjis_pad(fields["支店コード"], 3)
      body << sjis_pad(fields["預金種目"], 1)
      body << sjis_pad(fields["口座番号"], 7)
      body << sjis_pad(fields["受取人名カナ"], 30)
      body << digits(fields["振込金額"], 10)
      body << sjis_pad(fields["顧客コード"], 10)
      pad_record(body)
    end

    def render_trailer(count, total)
      body = "".b
      body << "8".b
      body << digits(count, 6)
      body << digits(total, 12)
      pad_record(body)
    end

    def render_end
      pad_record("9".b)
    end

    def sjis_pad(text, width)
      encoded = text.to_s.encode("Shift_JIS").b
      gap = width - encoded.bytesize
      raise "field wider than #{width}: #{text.inspect}" if gap.negative?

      encoded + (" ".b * gap)
    end

    def digits(value, width)
      text = Integer(value).to_s
      raise "number wider than #{width}" if text.length > width

      text.rjust(width, "0").b
    end

    def pad_record(body)
      gap = 120 - body.bytesize
      raise "record wider than 120 (#{body.bytesize})" if gap.negative?

      body + (" ".b * gap) + "\r\n".b
    end
  end
end
