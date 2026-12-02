# frozen_string_literal: true

require_relative "../../../lib/conversion"

# Template job: orders.csv + customers.csv → shipping label lines.
# Uses only Conversion::*; no Zengin types. See AGENTS.md and this folder's README.
module SimpleConverter
  LOOKUP_KEY = "customer_id"

  # columns: [] → CSV headers become Record field keys. key: marks the Lookup column.
  ORDERS_SCHEMA = Conversion::Schema.new(columns: [], encoding: "UTF-8")
  CUSTOMERS_SCHEMA = Conversion::Schema.new(columns: [], encoding: "UTF-8", key: LOOKUP_KEY)

  # Job-local output type. #line must exist so Runner finalize can drop by row.
  Label = Data.define(:reader, :line, :fields) do
    def order_id = fields.fetch("order_id")
    def issue(rule, field: "", value: "")
      Conversion::Issue.new(rule: rule, reader: reader, row: line, field: field, value: value)
    end
  end

  # Field mapping only: Record + lookup row → Label.
  class Converter
    def convert(order, customer)
      Label.new(
        reader: order.reader,
        line: order.line,
        fields: {
          "order_id" => order["order_id"].to_s,
          "customer_name" => customer["name"].to_s,
          "region" => customer["region"].to_s,
          "sku" => order["sku"].to_s,
          "qty" => Integer(order["qty"].to_s, 10)
        }.freeze
      )
    end
  end

  # Per-row rules + narrow accumulator (@seen_orders) for cross-record uniqueness.
  class Validator
    QTY_POSITIVE = Conversion::Rule.new(
      name: "Quantity positive",
      behavior: :skip,
      message: "qty must be a positive integer"
    )

    CUSTOMER_EXISTS = Conversion::Rule.new(
      name: "Customer exists",
      behavior: :skip,
      message: "customer_id must exist in the customer master"
    )

    UNIQUE_ORDER = Conversion::Rule.new(
      name: "Order id unique per file",
      behavior: :skip,
      message: "at most one label per order_id per file"
    )

    def initialize(lookup:)
      @lookup = lookup
      @seen_orders = Hash.new { |hash, id| hash[id] = [] }
    end

    def validate_input(order)
      qty = order["qty"].to_s
      ok = qty.match?(/\A[1-9]\d*\z/)
      Conversion::Trace.record(QTY_POSITIVE.name, "evaluated", ok ? "passed" : "failed")
      ok ? [] : [order.issue(QTY_POSITIVE, field: "qty", value: qty)]
    end

    def validate_lookup(order)
      code = order["customer_id"].to_s
      ok = !@lookup.find(code).nil?
      Conversion::Trace.record(CUSTOMER_EXISTS.name, "evaluated", ok ? "passed" : "failed")
      ok ? [] : [order.issue(CUSTOMER_EXISTS, field: "customer_id", value: code)]
    end

    def validate_output(_label)
      []
    end

    def observe_output(label)
      @seen_orders[label.order_id] << label
    end

    def finalize
      duplicated = @seen_orders.each_value.select { |group| group.size > 1 }.flatten
      Conversion::Trace.record(UNIQUE_ORDER.name, "evaluated", duplicated.empty? ? "passed" : "failed")
      duplicated.map { |label| label.issue(UNIQUE_ORDER, field: "order_id", value: label.order_id) }
    end

    def validate_rendered(_rendered)
      []
    end
  end

  # Writer boundary: may materialize the outputs enumerable.
  class Renderer
    HEADERS = %w[order_id customer_name region sku qty].freeze

    def render(labels, _params)
      rows = labels.map { |label| HEADERS.map { |column| label.fields[column].to_s } }
      ([HEADERS] + rows).map { |row| row.join(",") }.join("\n") + "\n"
    end
  end

  # Wire readers → Lookup → Conversion::Runner (do not reimplement the loop).
  def self.run(orders_path:, customers_path:)
    orders = Conversion::CsvReader.new(path: orders_path, schema: ORDERS_SCHEMA)
    customers = Conversion::CsvReader.new(path: customers_path, schema: CUSTOMERS_SCHEMA)
    lookup, lookup_issues = customers.load_lookup

    # Prepend master issues as [nil, issues]; abort stops before source rows.
    source = Enumerator.new do |yielder|
      yielder << [nil, lookup_issues] unless lookup_issues.empty?
      next if lookup_issues.any? { |issue| issue.behavior == :abort }

      orders.each { |pair| yielder << pair }
    end

    result = Conversion::Runner.new(
      source: source,
      lookup: lookup,
      converter: Converter.new,
      validator: Validator.new(lookup: lookup),
      renderer: Renderer.new,
      params: {},
      lookup_key: LOOKUP_KEY
    ).call

    {
      "status" => result["status"],
      "labels" => result["rendered"],
      "issues" => result["issues"],
      "trace" => result["trace"]
    }
  end
end
