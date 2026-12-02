# frozen_string_literal: true

require_relative "records"
require_relative "boundary_codecs"
require_relative "zengin_conversion"
require_relative "zengin_validator"

module ZenginConverter
  # Single-path orchestrator over immutable Payment, Account, Transfer, and Issue values.
  # Runner honors the behavior declared on each Rule:
  #   :replace -> record the issue and keep processing (geta 〓 already substituted at boundary)
  #   :skip    -> evaluate and record all errors, omit the affected line from output
  #   :abort   -> abort the conversion immediately and emit no output
  #
  # Trace counts flow through Trace.with / Trace.record (thread-local), not method arguments.
  class Runner
    UNEXPECTED_ERROR = Rule.new(
      name: "Conversion runtime error",
      behavior: :abort,
      message: "unexpected error aborted conversion"
    )

    class AbortRun < StandardError
      attr_reader :issues

      def initialize(issues)
        @issues = issues
        super("conversion aborted")
      end
    end

    def initialize(payments_path:, accounts_path:, params:, renderer: OutputRenderer.new)
      @payments_reader = InputReader.new(path: payments_path, encoding: "Windows-31J")
      @accounts_reader = InputReader.new(path: accounts_path, encoding: "UTF-8")
      @params = params
      @renderer = renderer
    end

    def call
      Trace.with(Trace.new) do
        issues = []

        accounts, account_issues = @accounts_reader.read_accounts(key: "取引先コード")
        issues = apply_issues(issues, account_issues)

        converter = ZenginConversion.new(params: @params)
        validator = ZenginValidator.new(accounts: accounts)

        transfers, issues = convert_payments(accounts, converter, validator, issues)
        transfers, issues = filter_batch(transfers, validator, issues)

        zengin, journal = @renderer.render(transfers, @params)
        issues = apply_issues(issues, validator.validate_zengin_file(zengin))

        build_result("completed", issues, zengin, journal)
      rescue AbortRun => e
        build_result("aborted", e.issues, nil, nil)
      rescue StandardError => e
        build_result("aborted", issues + [unexpected_error_issue(e)], nil, nil)
      end
    end

    private

    def convert_payments(accounts, converter, validator, issues)
      transfers = []
      @payments_reader.each_payment do |payment, decode_issues|
        issues = apply_issues(issues, decode_issues)
        next if payment.nil?

        input_issues = validator.validate_payment(payment)
        issues = apply_issues(issues, input_issues)
        skip_input = skip?(input_issues)
        next if !skip_input && on_hold?(payment, converter)

        account_issues = validator.validate_account(payment)
        issues = apply_issues(issues, account_issues)
        next if skip_input || skip?(account_issues)

        transfer = converter.convert(payment, accounts.fetch(payment["取引先コード"]))
        output_issues = validator.validate_transfer(transfer)
        issues = apply_issues(issues, output_issues)
        transfers += [transfer] unless skip?(output_issues)
      end
      [transfers, issues]
    rescue AbortRun
      raise
    rescue StandardError => e
      raise AbortRun, issues + [unexpected_error_issue(e)]
    end

    def filter_batch(transfers, validator, issues)
      batch_issues = validator.validate_batch(transfers)
      issues = apply_issues(issues, batch_issues)
      return [transfers, issues] unless skip?(batch_issues)

      skipped_lines = batch_issues.select { |issue| issue.behavior == :skip }.to_h { |issue| [issue.row, true] }
      [transfers.reject { |transfer| skipped_lines.key?(transfer.line) }, issues]
    end

    def on_hold?(payment, converter)
      held = converter.on_hold?(payment)
      Trace.record(ZenginConversion::ON_HOLD_FILTER, "evaluated", *("matched" if held))
      held
    end

    def apply_issues(issues, step_issues)
      abort_at = step_issues.index { |issue| issue.behavior == :abort }
      recorded = abort_at ? step_issues.first(abort_at + 1) : step_issues
      updated = issues + recorded
      raise AbortRun, updated if abort_at

      updated
    end

    def skip?(step_issues)
      step_issues.any? { |issue| issue.behavior == :skip }
    end

    def unexpected_error_issue(error)
      Issue.new(rule: UNEXPECTED_ERROR, reader: nil, row: nil, field: "", value: "#{error.class}: #{error.message}")
    end

    def build_result(status, issues, zengin, journal)
      {
        "status" => status,
        "issues" => issues.map(&:to_h),
        "zengin" => zengin,
        "journal" => journal,
        "trace" => Trace.to_h
      }
    end
  end
end
