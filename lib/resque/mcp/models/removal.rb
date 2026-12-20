# frozen_string_literal: true

module Resque
  module Mcp
    module Models
      # Outcome of a single clear. `failure` is the deleted record with the
      # index it was found at; `remaining_failures` is the length of its
      # list afterwards, nil if that read failed.
      Removal = Data.define(:failure, :remaining_failures)
    end
  end
end
