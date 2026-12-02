# frozen_string_literal: true

require_relative "conversion/rule"
require_relative "conversion/issue"
require_relative "conversion/record"
require_relative "conversion/trace"
require_relative "conversion/schema"
require_relative "conversion/lookup"
require_relative "conversion/reader"
require_relative "conversion/runner"

# Generic conversion core.
#
# Streaming contract: Runner and job validators/converters consume Enumerables
# (`each` / `find` / `select`). They must not require Array. Readers may buffer
# internally; CsvReader currently binreads the file — swap the Reader to change that.
module Conversion
end
