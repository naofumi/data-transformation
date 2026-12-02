# frozen_string_literal: true

require_relative "../conversion"
require_relative "conversion"
require_relative "validator"
require_relative "renderers"

module ZenginConverter
  LOOKUP_KEY = "取引先コード"

  PAYMENTS_SCHEMA = Conversion::Schema.new(
    columns: [],
    encoding: "Windows-31J"
  )

  ACCOUNTS_SCHEMA = Conversion::Schema.new(
    columns: [],
    encoding: "UTF-8",
    key: LOOKUP_KEY
  )

  DUPLICATE_ACCOUNT = Conversion::Rule.new(
    name: "Account master Torikisaki code unique",
    behavior: :abort,
    message: "duplicate 取引先コード in the account master"
  )

  # Job facade: wires CsvReaders, MemoryLookup, and Conversion::Runner.
  class Runner
    def initialize(payments_path:, accounts_path:, params:, renderer: OutputRenderer.new)
      @payments_path = payments_path
      @accounts_path = accounts_path
      @params = params
      @renderer = renderer
    end

    def call
      payments = InputReader.new(path: @payments_path, schema: PAYMENTS_SCHEMA)
      accounts_reader = InputReader.new(
        path: @accounts_path,
        schema: ACCOUNTS_SCHEMA,
        duplicate_key_rule: DUPLICATE_ACCOUNT
      )

      lookup, lookup_issues = accounts_reader.load_lookup
      preloaded = PrependIssues.new(payments, lookup_issues)

      result = Conversion::Runner.new(
        source: preloaded,
        lookup: lookup,
        converter: ZenginConversion.new(params: @params),
        validator: ZenginValidator.new(lookup: lookup),
        renderer: @renderer,
        params: @params,
        lookup_key: LOOKUP_KEY
      ).call

      rendered = result.delete("rendered")
      zengin, journal = rendered.is_a?(Array) ? rendered : [nil, nil]
      result.merge("zengin" => zengin, "journal" => journal)
    end
  end

  # CsvReader specialized for this job (alias surface for tests and docs).
  class InputReader < Conversion::CsvReader
    def initialize(path:, schema: PAYMENTS_SCHEMA, encoding: nil, duplicate_key_rule: nil)
      if encoding && encoding != schema.encoding
        schema = Conversion::Schema.new(columns: schema.columns, encoding: encoding, key: schema.key)
      end
      super(path: path, schema: schema, duplicate_key_rule: duplicate_key_rule)
    end

    # Back-compat enumerator used by existing tests.
    def each_payment(&block)
      each(&block)
    end
  end

  # Yields lookup-load issues before the payment stream (abort stops the stream).
  class PrependIssues
    include Enumerable

    def initialize(source, leading_issues)
      @source = source
      @leading_issues = leading_issues
    end

    def each
      return enum_for(:each) unless block_given?

      unless @leading_issues.empty?
        yield [nil, @leading_issues]
        return if @leading_issues.any? { |issue| issue.behavior == :abort }
      end

      @source.each { |pair| yield pair }
    end
  end
end

