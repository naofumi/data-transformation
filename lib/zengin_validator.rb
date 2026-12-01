# frozen_string_literal: true

require_relative "records"
require_relative "zengin_conversion"

module ZenginConverter
  # Domain validations for Zengin conversion.
  # Every rule declares its own failure behavior (:replace, :skip, or :abort) in its Rule
  # definition, and each check returns immutable Issue values built via the record's reader.
  class ZenginValidator
    TORIKISAKI_CODE_REQUIRED = Rule.new(
      name: "Torikisaki code required",
      behavior: :skip,
      message: "取引先コード is required (not blank)"
    )

    PAYMENT_AMOUNT_WHOLE_YEN = Rule.new(
      name: "Payment amount whole yen format",
      behavior: :skip,
      message: "支払金額 is a whole number of yen, digits with optional thousands commas"
    )

    MEMO_NOT_EMPTY = Rule.new(
      name: "Memo not empty",
      behavior: :skip,
      message: "摘要 should not be empty"
    )

    PAYEE_ACCOUNT_EXISTS = Rule.new(
      name: "Payee account exists in account master",
      behavior: :skip,
      message: "The payee's account is taken from 取引先口座マスタ by 取引先コード. If there is no entry, the row cannot be converted (error)."
    )

    PAYEE_KANA_ZENGIN_FORMAT = Rule.new(
      name: "Payee kana Zengin characters and 30 byte limit",
      behavior: :skip,
      output: "総合振込",
      message: "受取人名カナ uses only 全銀 characters (half-width katakana, digits, upper-case A–Z, space and ( ) . -; simplified here) and is at most 30 bytes in Shift_JIS"
    )

    TRANSFER_AMOUNT_IN_RANGE = Rule.new(
      name: "Transfer amount 1 to 9,999,999,999 yen",
      behavior: :skip,
      output: "総合振込",
      message: "振込金額 is between 1 and 9,999,999,999 yen"
    )

    JOURNAL_TEXT_WINDOWS_31J = Rule.new(
      name: "Journal text writable in Windows-31J",
      behavior: :replace,
      output: "仕訳",
      message: "Characters that cannot be written in Windows-31J are replaced with 〓 and reported with field and codepoint (R2)"
    )

    UNIQUE_PAYEE_PER_FILE = Rule.new(
      name: "One transfer per Torikisaki code per file",
      behavior: :skip,
      output: "総合振込",
      message: "At most one transfer per 取引先コード per file"
    )

    ZENGIN_TRAILER_INTEGRITY = Rule.new(
      name: "Zengin trailer count and total match data records",
      behavior: :abort,
      output: "総合振込",
      message: "The trailer's count and total equal the data records in the file"
    )

    def initialize(accounts:)
      @accounts = accounts
    end

    def validate_payment(payment, trace)
      Verdict.new(issues: [], trace: trace)
        .then { |verdict| check(verdict, payment, "取引先コード", TORIKISAKI_CODE_REQUIRED, payment["取引先コード"].to_s) { |value| !value.strip.empty? } }
        .then { |verdict| check(verdict, payment, "支払金額", PAYMENT_AMOUNT_WHOLE_YEN, payment["支払金額"].to_s) { |value| value.match?(ZenginConversion::YEN) } }
        .then { |verdict| check(verdict, payment, "摘要", MEMO_NOT_EMPTY, payment["摘要"].to_s) { |value| !value.strip.empty? } }
    end

    def validate_account(payment, trace)
      verdict = Verdict.new(issues: [], trace: trace)
      code = payment["取引先コード"].to_s
      return verdict if code.strip.empty?

      check(verdict, payment, "取引先コード", PAYEE_ACCOUNT_EXISTS, code) { |value| @accounts.key?(value) }
    end

    def validate_transfer(transfer, trace)
      Verdict.new(issues: [], trace: trace)
        .then { |verdict| check(verdict, transfer, "受取人名カナ", PAYEE_KANA_ZENGIN_FORMAT, transfer.zengin["受取人名カナ"]) { |value| ZenginText.new(value, max_bytes: 30).valid? } }
        .then { |verdict| check(verdict, transfer, "振込金額", TRANSFER_AMOUNT_IN_RANGE, transfer.zengin["振込金額"]) { |value| value.is_a?(Integer) && value.between?(1, 9_999_999_999) } }
        .then { |verdict| check_windows_31j(verdict, transfer, "取引先名") }
        .then { |verdict| check_windows_31j(verdict, transfer, "摘要") }
    end

    def validate_batch(transfers, trace)
      duplicated = transfers.group_by(&:customer_code).values.select { |group| group.size > 1 }.flatten
      found = duplicated.map do |transfer|
        transfer.issue(UNIQUE_PAYEE_PER_FILE, field: "取引先コード", value: transfer.customer_code)
      end
      Verdict.new(issues: [], trace: trace).checked(UNIQUE_PAYEE_PER_FILE, found)
    end

    def validate_zengin_file(bytes, trace)
      trailer = ZenginTrailer.new(bytes)
      found = if trailer.matches_data?
                []
              else
                [Issue.new(rule: ZENGIN_TRAILER_INTEGRITY, reader: nil, row: nil, field: "",
                           value: "#{trailer.count}/#{trailer.total}")]
              end
      Verdict.new(issues: [], trace: trace).checked(ZENGIN_TRAILER_INTEGRITY, found)
    end

    private

    def check(verdict, record, field, rule, value)
      found = yield(value) ? [] : [record.issue(rule, field: field, value: value)]
      verdict.checked(rule, found)
    end

    def check_windows_31j(verdict, transfer, field)
      found = Windows31jText.new(transfer.journal[field]).unwritable_codepoints.map do |codepoint|
        transfer.issue(JOURNAL_TEXT_WINDOWS_31J, field: field, value: codepoint)
      end
      verdict.checked(JOURNAL_TEXT_WINDOWS_31J, found)
    end
  end

  class ZenginText
    def initialize(text, max_bytes:)
      @text = text.to_s
      @max_bytes = max_bytes
    end

    def valid?
      @text.match?(/\A[0-9A-Z ().\-\uFF61-\uFF9F]*\z/) && @text.encode("Shift_JIS").bytesize <= @max_bytes
    rescue Encoding::UndefinedConversionError
      false
    end
  end

  class Windows31jText
    def initialize(text)
      @text = text.to_s
    end

    def unwritable_codepoints
      found = []
      @text.encode("Windows-31J", fallback: lambda { |char|
        found << format("U+%04X", char.ord)
        GETA
      })
      found
    end
  end

  class ZenginTrailer
    LINE = 122

    def initialize(bytes)
      return if bytes.nil? || (bytes.bytesize % LINE) != 0

      bodies = (bytes.bytesize / LINE).times.map { |index| bytes.byteslice(index * LINE, 120) }
      @data = bodies.select { |body| body.byteslice(0, 1) == "2" }
      @trailer = bodies.find { |body| body.byteslice(0, 1) == "8" }
    end

    def count
      @trailer ? @trailer.byteslice(1, 6).to_i : -1
    end

    def total
      @trailer ? @trailer.byteslice(7, 12).to_i : -1
    end

    def matches_data?
      !@trailer.nil? && count == @data.size && total == @data.sum { |body| body.byteslice(46, 10).to_i }
    end
  end
end
