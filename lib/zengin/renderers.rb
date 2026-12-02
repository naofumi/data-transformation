# frozen_string_literal: true

require "csv"
require "date"
require_relative "../conversion"

module ZenginConverter
  # Writer boundary: accepts an Enumerable of Transfer (may materialize once for trailer totals).
  class OutputRenderer
    JOURNAL_COLUMNS = %w[日付 取引先コード 取引先名 支払金額 振込手数料 振込金額 摘要].freeze

    def render(transfers, params)
      list = transfers.to_a
      [render_zengin(list, params), render_journal(list)]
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
      csv.encode("Windows-31J", fallback: ->(_char) { Conversion::GETA })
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
