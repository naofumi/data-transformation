# frozen_string_literal: true

require_relative "trace"
require_relative "rule"
require_relative "issue"

module Conversion
  # Generic two-phase orchestrator.
  #
  # Streaming contract:
  #   - `source` is an Enumerable yielding [record, decode_issues] (Reader#each).
  #   - The converter and validator see one record / one output at a time.
  #   - Cross-record rules run in `#finalize` using the validator's own accumulators.
  #   - Never pass Arrays into validator/converter APIs; materialization for rendering
  #     happens only at the writer boundary after finalization.
  #
  # Phases:
  #   1. Stream: decode → validate_input → convert → validate_output → observe_output
  #   2. Finalize: validator.finalize → drop outputs implicated by :skip cross-record issues
  #   3. Render + optional validate_rendered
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

    def initialize(source:, lookup:, converter:, validator:, renderer:, params:, lookup_key:)
      @source = source
      @lookup = lookup
      @converter = converter
      @validator = validator
      @renderer = renderer
      @params = params
      @lookup_key = lookup_key
    end

    def call
      Trace.with do
        issues = []
        outputs = []

        # Phase 1 — stream source rows
        @source.each do |record, decode_issues|
          issues = apply_issues(issues, decode_issues)
          next if record.nil?

          input_issues = @validator.validate_input(record)
          issues = apply_issues(issues, input_issues)
          skip_input = skip?(input_issues)
          next if !skip_input && on_hold?(record)

          lookup_issues = @validator.validate_lookup(record)
          issues = apply_issues(issues, lookup_issues)
          next if skip_input || skip?(lookup_issues)

          matched = @lookup.find(record[@lookup_key])
          output = @converter.convert(record, matched)
          output_issues = @validator.validate_output(output)
          issues = apply_issues(issues, output_issues)
          next if skip?(output_issues)

          @validator.observe_output(output)
          outputs << output
        end

        # Phase 2 — cross-record finalization (validator-owned accumulators)
        finalize_issues = @validator.finalize
        issues = apply_issues(issues, finalize_issues)
        if skip?(finalize_issues)
          skipped_rows = finalize_issues.select { |issue| issue.behavior == :skip }.to_h { |issue| [issue.row, true] }
          outputs = outputs.reject { |output| skipped_rows.key?(output.line) }
        end

        # Writer boundary may traverse the enumerable (and may materialize once).
        rendered = @renderer.render(outputs.each, @params)
        issues = apply_issues(issues, @validator.validate_rendered(rendered))

        build_result("completed", issues, rendered)
      rescue AbortRun => e
        build_result("aborted", e.issues, nil)
      rescue StandardError => e
        build_result("aborted", issues + [unexpected_error_issue(e)], nil)
      end
    end

    private

    def on_hold?(record)
      return false unless @converter.respond_to?(:on_hold?)

      held = @converter.on_hold?(record)
      if @converter.class.const_defined?(:ON_HOLD_FILTER)
        Trace.record(@converter.class::ON_HOLD_FILTER, "evaluated", *("matched" if held))
      end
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

    def build_result(status, issues, rendered)
      {
        "status" => status,
        "issues" => issues.map(&:to_h),
        "rendered" => rendered,
        "trace" => Trace.to_h
      }
    end
  end
end

