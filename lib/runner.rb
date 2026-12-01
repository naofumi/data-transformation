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
  class Runner
    UNEXPECTED_ERROR = Rule.new(
      name: "Conversion runtime error",
      behavior: :abort,
      message: "unexpected error aborted conversion"
    )

    class AbortRun < StandardError
      attr_reader :issues, :trace

      def initialize(issues, trace = nil)
        @issues = issues
        @trace = trace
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
      trace = Trace.new
      issues = []

      accounts, account_issues = @accounts_reader.read_accounts(key: "取引先コード")
      issues = apply_issues(issues, account_issues)

      converter = ZenginConversion.new(params: @params)
      validator = ZenginValidator.new(accounts: accounts)

      transfers, issues, trace = convert_payments(accounts, converter, validator, issues, trace)
      transfers, issues, trace = filter_batch(transfers, validator, issues, trace)

      zengin, journal = @renderer.render(transfers, @params)
      verdict = validator.validate_zengin_file(zengin, trace)
      trace = verdict.trace
      issues = apply_issues(issues, verdict.issues)

      build_result("completed", issues, zengin, journal, trace)
    rescue AbortRun => e
      build_result("aborted", e.issues, nil, nil, e.trace || trace)
    rescue StandardError => e
      build_result("aborted", issues + [unexpected_error_issue(e)], nil, nil, trace)
    end

    private

    def convert_payments(accounts, converter, validator, issues, trace)
      transfers = []
      @payments_reader.each_payment do |payment, decode_issues|
        issues = apply_issues(issues, decode_issues)
        next if payment.nil?

        input = validator.validate_payment(payment, trace)
        trace = input.trace
        issues = apply_issues(issues, input.issues)
        skip_input = skip?(input.issues)
        unless skip_input
          held, trace = on_hold?(payment, converter, trace)
          next if held
        end

        account = validator.validate_account(payment, trace)
        trace = account.trace
        issues = apply_issues(issues, account.issues)
        next if skip_input || skip?(account.issues)

        transfer = converter.convert(payment, accounts.fetch(payment["取引先コード"]))
        output = validator.validate_transfer(transfer, trace)
        trace = output.trace
        issues = apply_issues(issues, output.issues)
        transfers += [transfer] unless skip?(output.issues)
      end
      [transfers, issues, trace]
    rescue AbortRun => e
      raise AbortRun.new(e.issues, trace)
    rescue StandardError => e
      raise AbortRun.new(issues + [unexpected_error_issue(e)], trace)
    end

    def filter_batch(transfers, validator, issues, trace)
      batch = validator.validate_batch(transfers, trace)
      issues = apply_issues(issues, batch.issues)
      return [transfers, issues, batch.trace] unless skip?(batch.issues)

      skipped_lines = batch.issues.select { |issue| issue.behavior == :skip }.to_h { |issue| [issue.row, true] }
      [transfers.reject { |transfer| skipped_lines.key?(transfer.line) }, issues, batch.trace]
    end

    def on_hold?(payment, converter, trace)
      held = converter.on_hold?(payment)
      [held, trace.record(ZenginConversion::ON_HOLD_FILTER, "evaluated", *("matched" if held))]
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

    def build_result(status, issues, zengin, journal, trace)
      {
        "status" => status,
        "issues" => issues.map(&:to_h),
        "zengin" => zengin,
        "journal" => journal,
        "trace" => trace.to_h
      }
    end
  end
end
