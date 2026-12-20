# frozen_string_literal: true

module Resque
  module Mcp
    module Models
      # Outcome of a single retry. `failure` is the record as found before
      # this call, with the index it was found at; `retried_at` is the
      # stamp this call wrote. `record_status` is :stamped, :removed, or —
      # with the job already enqueued — :not_removed (the record changed
      # concurrently) or :remove_failed (Redis raised on the delete).
      Requeue = Data.define(:failure, :record_status, :retried_at)
    end
  end
end
