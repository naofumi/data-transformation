# frozen_string_literal: true

require "json"
require_relative "lib/simple_converter"

root = __dir__
result = SimpleConverter.run(
  orders_path: File.join(root, "fixtures/orders.csv"),
  customers_path: File.join(root, "fixtures/customers.csv")
)

puts "status: #{result["status"]}"
puts
puts "labels:"
puts result["labels"]
puts
puts "issues:"
result["issues"].each do |issue|
  puts "- line #{issue["row"]}: #{issue["rule"]} (#{issue["action"]}) value=#{issue["value"].inspect}"
end
