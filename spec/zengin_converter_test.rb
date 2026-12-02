# frozen_string_literal: true

require "csv"
require "fileutils"
require "minitest/autorun"
require "tmpdir"
require_relative "../lib/zengin_converter"

class ZenginConverterTest < Minitest::Test
  PAYMENTS = File.expand_path("fixtures/payments.csv", __dir__)
  ACCOUNTS = File.expand_path("fixtures/accounts.csv", __dir__)

  PARAMS = {
    "client_code" => "1234567890",
    "client_name" => "ｻﾝﾌﾟﾙｼﾖｳｼﾞ(ｶ",
    "transfer_date" => "2026-11-25",
    "bank_code" => "0005",
    "branch_code" => "001",
    "account_type" => "1",
    "account_number" => "7777777"
  }.freeze

  def setup
    @tmpdirs = []
  end

  def teardown
    @tmpdirs.each { |dir| FileUtils.remove_entry(dir) }
  end

  def test_example_fixture_delivers_valid_transfers_replaces_unwritable_kanji_and_reports_all_skipped_rows
    result = ZenginConverter.run(payments_path: PAYMENTS, accounts_path: ACCOUNTS, params: PARAMS)

    assert_equal "completed", result["status"]

    expected_zengin = [
      { "customer" => "A01", "amount" => 119_670, "bank" => "0005", "branch" => "001", "account_type" => "1", "account" => "1234567", "name" => "ｻﾝﾌﾟﾙ(ｶ" },
      { "customer" => "A03", "amount" => 8_000,   "bank" => "0009", "branch" => "100", "account_type" => "1", "account" => "7654321", "name" => "ﾃｽﾄｼﾖｳｼﾞ" }
    ]
    assert_zengin(result["zengin"], expected_zengin, 2, 127_670)

    expected_journal = [
      ["2026-11-25", "A01", "㈱サンプル", "120000", "330", "119670", "11月分\uFF5E"],
      ["2026-11-25", "A03", "〓野商事", "8000", "0", "8000", "追加"]
    ]
    assert_journal(result["journal"], expected_journal)

    raw_journal = result["journal"].b
    assert_includes raw_journal, "\x81\x60".b # U+FF5E fullwidth tilde
    assert_includes raw_journal, "\x81\xAC".b # U+3013 geta 〓
    assert_includes raw_journal, "\x87\x8A".b # U+3231 ㈱

    summary = result["issues"].map { |i| [i["file"], i["row"], i["rule"], i["behavior"], i["action"], i["value"]] }
    assert_equal [
      ["payments.csv", 4, "Memo not empty", "skip", "skipped", ""],
      ["payments.csv", 5, "Payee account exists in account master", "skip", "skipped", "Z99"],
      ["payments.csv", 6, "Payee kana Zengin characters and 30 byte limit", "skip", "skipped", "山田商店"],
      ["payments.csv", 7, "Torikisaki code required", "skip", "skipped", ""],
      ["payments.csv", 8, "Journal text writable in Windows-31J", "replace", "replaced", "U+20BB7"],
      ["payments.csv", 9, "Payment amount whole yen format", "skip", "skipped", "12x"]
    ], summary

    assert_equal 5, result["trace"].dig("On-hold payment not transferred", "evaluated")
    assert_equal 1, result["trace"].dig("On-hold payment not transferred", "matched")
    assert_equal 1, result["trace"].dig("Zengin trailer count and total match data records", "passed")
  end

  def test_payment_is_an_immutable_data_class_sharing_one_reader_reference
    reader = ZenginConverter::InputReader.new(path: PAYMENTS, schema: ZenginConverter::PAYMENTS_SCHEMA)
    pairs = reader.each.to_a
    payments = pairs.map(&:first)

    assert_operator Conversion::Record, :<, Data
    assert_equal %i[reader line fields], Conversion::Record.members
    assert_equal 8, payments.size
    payments.each do |payment|
      assert_predicate payment, :frozen?
      assert_same reader, payment.reader
      assert_same reader.file_name, payment.file_name
    end

    rule = ZenginConverter::ZenginValidator::MEMO_NOT_EMPTY
    issue = payments[2].issue(rule, field: "摘要", value: "")
    assert_equal "payments.csv", issue.file
    assert_equal 4, issue.row
    assert_includes issue.formatted_message, "payments.csv:line 4"
  end

  def test_input_encoding_error_replaces_bad_bytes_with_geta_reports_and_does_not_halt
    # Valid payment except memo contains lone 0x81 invalid Windows-31J byte
    bad_memo_line = "A01,120000,,11\x8C\x8E\x95\xAA\x81".b
    path = write_bytes("payments.csv", header_line + "\r\n".b + bad_memo_line + "\r\n".b)

    result = ZenginConverter.run(payments_path: path, accounts_path: ACCOUNTS, params: PARAMS)

    assert_equal "completed", result["status"]
    assert_equal 1, result["issues"].size
    issue = result["issues"].first
    assert_equal "payments.csv", issue["file"]
    assert_equal 2, issue["row"]
    assert_equal "Input text valid in source encoding", issue["rule"]
    assert_equal "replace", issue["behavior"]
    assert_equal "replaced", issue["action"]
    assert_equal "81", issue["value"]

    assert_zengin(result["zengin"], [
      { "customer" => "A01", "amount" => 119_670, "bank" => "0005", "branch" => "001", "account_type" => "1", "account" => "1234567", "name" => "ｻﾝﾌﾟﾙ(ｶ" }
    ], 1, 119_670)
    assert_journal(result["journal"], [
      ["2026-11-25", "A01", "㈱サンプル", "120000", "330", "119670", "11月分〓"]
    ])
  end

  def test_validation_errors_report_every_violation_on_the_same_row_and_across_rows_in_one_run
    # Line 2: unknown account Z99 + invalid yen 12x + blank memo (3 pre-conversion errors on 1 row)
    # Line 3: A04 has kanji kana (山田商店) AND gross 500 - fee 440 = 60, whereas gross 300 - fee 440 = -140 (2 output errors on 1 row)
    # Line 4: A01 valid
    lines = [
      header_line,
      "Z99,12x,,".b,
      "A04,300,,test".encode("Windows-31J").b,
      "A01,10000,,ok".encode("Windows-31J").b
    ].join("\r\n".b) + "\r\n".b
    path = write_bytes("payments.csv", lines)

    result = ZenginConverter.run(payments_path: path, accounts_path: ACCOUNTS, params: PARAMS)

    assert_equal "completed", result["status"]
    reported = result["issues"].map { |i| [i["row"], i["rule"], i["action"]] }
    assert_equal [
      [2, "Payment amount whole yen format", "skipped"],
      [2, "Memo not empty", "skipped"],
      [2, "Payee account exists in account master", "skipped"],
      [3, "Payee kana Zengin characters and 30 byte limit", "skipped"],
      [3, "Transfer amount 1 to 9,999,999,999 yen", "skipped"]
    ], reported

    assert_zengin(result["zengin"], [
      { "customer" => "A01", "amount" => 9_890, "bank" => "0005", "branch" => "001", "account_type" => "1", "account" => "1234567", "name" => "ｻﾝﾌﾟﾙ(ｶ" }
    ], 1, 9_890)
  end

  def test_duplicate_payee_transfers_in_same_file_are_both_skipped_and_reported
    lines = [
      header_line,
      "A01,10000,,first-ok".encode("Windows-31J").b,
      "A03,25000,,dup-1".encode("Windows-31J").b,
      "A03,8000,,dup-2".encode("Windows-31J").b
    ].join("\r\n".b) + "\r\n".b
    path = write_bytes("payments.csv", lines)

    result = ZenginConverter.run(payments_path: path, accounts_path: ACCOUNTS, params: PARAMS)

    assert_equal "completed", result["status"]
    dup_issues = result["issues"].select { |i| i["rule"] == "One transfer per Torikisaki code per file" }
    assert_equal [[3, "skipped", "A03"], [4, "skipped", "A03"]],
                 dup_issues.map { |i| [i["row"], i["action"], i["value"]] }

    assert_zengin(result["zengin"], [
      { "customer" => "A01", "amount" => 9_890, "bank" => "0005", "branch" => "001", "account_type" => "1", "account" => "1234567", "name" => "ｻﾝﾌﾟﾙ(ｶ" }
    ], 1, 9_890)
    assert_journal(result["journal"], [
      ["2026-11-25", "A01", "㈱サンプル", "10000", "110", "9890", "first-ok"]
    ])
  end

  def test_duplicate_account_master_code_aborts_immediately
    extra = File.read(ACCOUNTS, mode: "r:UTF-8") + "A01,dup,0005,001,1,2222222,ABC,先方\n"
    path = write_bytes("accounts.csv", extra.encode("UTF-8"))

    result = ZenginConverter.run(payments_path: PAYMENTS, accounts_path: path, params: PARAMS)

    assert_equal "aborted", result["status"]
    assert_nil result["zengin"]
    assert_nil result["journal"]
    assert_equal 1, result["issues"].size

    issue = result["issues"].first
    assert_equal "accounts.csv", issue["file"]
    assert_equal 5, issue["row"]
    assert_equal "Account master Torikisaki code unique", issue["rule"]
    assert_equal "abort", issue["behavior"]
    assert_equal "aborted", issue["action"]
    assert_equal "A01", issue["value"]
  end

  def test_corrupted_zengin_trailer_aborts_conversion_and_emits_no_outputs
    broken_renderer = Class.new(ZenginConverter::OutputRenderer) do
      def render_zengin(transfers, params)
        render_header(params) + render_trailer(999, 0) + render_end
      end
    end.new

    result = ZenginConverter::Runner.new(
      payments_path: PAYMENTS,
      accounts_path: ACCOUNTS,
      params: PARAMS,
      renderer: broken_renderer
    ).call

    assert_equal "aborted", result["status"]
    assert_nil result["zengin"]
    assert_nil result["journal"]
    abort_issue = result["issues"].last
    assert_equal "Zengin trailer count and total match data records", abort_issue["rule"]
    assert_equal "abort", abort_issue["behavior"]
    assert_equal "aborted", abort_issue["action"]
  end

  def test_other_unexpected_errors_abort_conversion_immediately
    bad_params = PARAMS.merge("transfer_date" => "not-a-valid-date")
    result = ZenginConverter.run(payments_path: PAYMENTS, accounts_path: ACCOUNTS, params: bad_params)

    assert_equal "aborted", result["status"]
    assert_nil result["zengin"]
    assert_nil result["journal"]
    assert_equal "abort", result["issues"].last["behavior"]
    assert_equal "aborted", result["issues"].last["action"]
  end

  def test_input_encoding_error_in_amount_replaces_with_geta_and_reports_both_encoding_and_validation_issues
    path = write_bytes("payments.csv", header_line + "\r\n".b + "A01,\x81,,ok".b + "\r\n".b)
    result = ZenginConverter.run(payments_path: path, accounts_path: ACCOUNTS, params: PARAMS)

    assert_equal "completed", result["status"]
    assert_equal [
      [2, "Input text valid in source encoding", "replace", "replaced", "81"],
      [2, "Payment amount whole yen format", "skip", "skipped", "〓"]
    ], result["issues"].map { |i| [i["row"], i["rule"], i["behavior"], i["action"], i["value"]] }
    assert_zengin(result["zengin"], [], 0, 0)
    assert_journal(result["journal"], [])
  end

  def test_malformed_csv_quoting_aborts_immediately
    path = write_bytes("payments.csv", header_line + "\r\n".b + "A01,\"unterminated,1000,memo\r\n".b)
    result = ZenginConverter.run(payments_path: path, accounts_path: ACCOUNTS, params: PARAMS)

    assert_equal "aborted", result["status"]
    assert_nil result["zengin"]
    assert_nil result["journal"]
    assert_equal "CSV syntax well-formed", result["issues"].last["rule"]
    assert_equal "aborted", result["issues"].last["action"]
  end

  def test_rule_rejects_unknown_behavior_at_definition_time
    assert_raises(ArgumentError) do
      Conversion::Rule.new(name: "Bad", behavior: :warn, message: "not allowed")
    end
  end

  def test_memory_lookup_exposes_find_and_select_not_hash_fetch
    reader = ZenginConverter::InputReader.new(
      path: ACCOUNTS,
      schema: ZenginConverter::ACCOUNTS_SCHEMA,
      duplicate_key_rule: ZenginConverter::DUPLICATE_ACCOUNT
    )
    lookup, issues = reader.load_lookup

    assert_empty issues
    assert_kind_of Conversion::MemoryLookup, lookup
    assert_operator lookup, :is_a?, Conversion::Lookup
    refute_respond_to lookup, :[]
    refute_respond_to lookup, :fetch
    assert_equal "㈱サンプル", lookup.find("A01")["取引先名"]
    assert_nil lookup.find("missing")
    assert_equal %w[A01 A03 A04], lookup.select { true }.map { |row| row["取引先コード"] }.sort
  end

  def test_runner_and_validator_consume_enumerable_sources_not_arrays
    payments = ZenginConverter::InputReader.new(path: PAYMENTS, schema: ZenginConverter::PAYMENTS_SCHEMA)
    assert_operator payments.each, :is_a?, Enumerator
    refute_kind_of Array, payments.each

    lookup, = ZenginConverter::InputReader.new(
      path: ACCOUNTS,
      schema: ZenginConverter::ACCOUNTS_SCHEMA,
      duplicate_key_rule: ZenginConverter::DUPLICATE_ACCOUNT
    ).load_lookup

    streamed = Object.new
    def streamed.each
      return enum_for(:each) unless block_given?

      # Only the first valid A01 payment from the fixture shape
      path = File.expand_path("fixtures/payments.csv", __dir__)
      reader = ZenginConverter::InputReader.new(path: path, schema: ZenginConverter::PAYMENTS_SCHEMA)
      reader.each do |payment, issues|
        yield [payment, issues]
      end
    end

    validator = ZenginConverter::ZenginValidator.new(lookup: lookup)
    refute_respond_to validator, :validate_batch

    result = Conversion::Runner.new(
      source: streamed,
      lookup: lookup,
      converter: ZenginConverter::ZenginConversion.new(params: PARAMS),
      validator: validator,
      renderer: ZenginConverter::OutputRenderer.new,
      params: PARAMS,
      lookup_key: "取引先コード"
    ).call

    assert_equal "completed", result["status"]
    zengin, journal = result["rendered"]
    assert_kind_of String, zengin
    assert_kind_of String, journal
  end

  def test_validator_finalize_uses_internal_payee_accumulator_without_row_array_argument
    lookup, = ZenginConverter::InputReader.new(
      path: ACCOUNTS,
      schema: ZenginConverter::ACCOUNTS_SCHEMA,
      duplicate_key_rule: ZenginConverter::DUPLICATE_ACCOUNT
    ).load_lookup
    validator = ZenginConverter::ZenginValidator.new(lookup: lookup)
    converter = ZenginConverter::ZenginConversion.new(params: PARAMS)
    reader = ZenginConverter::InputReader.new(path: PAYMENTS, schema: ZenginConverter::PAYMENTS_SCHEMA)

    Conversion::Trace.with do
      reader.each do |payment, _issues|
        next if payment.nil?
        next if validator.validate_input(payment).any? { |issue| issue.behavior == :skip }
        next if converter.on_hold?(payment)
        next if validator.validate_lookup(payment).any? { |issue| issue.behavior == :skip }

        transfer = converter.convert(payment, lookup.find(payment["取引先コード"]))
        next if validator.validate_output(transfer).any? { |issue| issue.behavior == :skip }

        validator.observe_output(transfer)
      end

      # Same path as Runner phase 2: no row Array argument; fixture uniqueness passes.
      assert_equal [], validator.finalize
      assert_equal 1, Conversion::Trace.to_h.dig("One transfer per Torikisaki code per file", "passed")
    end
  end

  private


  def assert_zengin(bytes, data_rows, count, total)
    assert_kind_of String, bytes
    assert_equal 0, bytes.bytesize % 122
    records = (bytes.bytesize / 122).times.map do |index|
      body = bytes.byteslice(index * 122, 120)
      assert_equal "\r\n".b, bytes.byteslice(index * 122 + 120, 2)
      assert body.dup.force_encoding("Shift_JIS").valid_encoding?
      body
    end

    assert_equal ["1", *Array.new(data_rows.size, "2"), "8", "9"], records.map { |b| slice_sjis(b, 0, 1) }
    data_rows.each_with_index do |expected, index|
      body = records[index + 1]
      assert_equal expected["bank"], slice_sjis(body, 1, 4).strip
      assert_equal expected["branch"], slice_sjis(body, 5, 3).strip
      assert_equal expected["account_type"], slice_sjis(body, 8, 1)
      assert_equal expected["account"], slice_sjis(body, 9, 7).strip
      assert_equal expected["name"], slice_sjis(body, 16, 30).rstrip
      assert_equal expected["amount"], slice_sjis(body, 46, 10).to_i
      assert_equal expected["customer"], slice_sjis(body, 56, 10).strip
    end

    trailer = records[-2]
    assert_equal count, slice_sjis(trailer, 1, 6).to_i
    assert_equal total, slice_sjis(trailer, 7, 12).to_i
  end

  def assert_journal(bytes, expected_rows)
    assert bytes.dup.force_encoding("Windows-31J").valid_encoding?
    decoded = bytes.dup.force_encoding("Windows-31J").encode("UTF-8")
    refute_includes decoded, "\uFFFD"
    refute_includes decoded, "\u301C"
    parsed = CSV.parse(decoded, headers: true)
    assert_equal %w[日付 取引先コード 取引先名 支払金額 振込手数料 振込金額 摘要], parsed.headers
    assert_equal expected_rows, parsed.map { |row| row.fields.map(&:to_s) }
  end

  def slice_sjis(body, start, length)
    body.byteslice(start, length).dup.force_encoding("Shift_JIS").encode("UTF-8")
  end

  def header_line
    File.binread(PAYMENTS).split("\r\n".b, 2).first
  end

  def write_bytes(name, bytes)
    dir = Dir.mktmpdir("zengin_converter")
    @tmpdirs << dir
    path = File.join(dir, name)
    File.binwrite(path, bytes)
    path
  end
end
