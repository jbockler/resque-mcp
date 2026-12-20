# frozen_string_literal: true

module Resque
  module Mcp
    module Models
      # Outcome of a single retry. `failure` is the record as verified,
      # before this call; `retried_at` is the stamp this call wrote (nil
      # unless `record_status` is :stamped). :unchanged means the job was
      # enqueued but the record moved concurrently and was left alone.
      Requeue = Data.define(:failure, :record_status, :retried_at)
    end
  end
end
