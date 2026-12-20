# frozen_string_literal: true

module Resque
  module Mcp
    module Tools
      class RetryFailure < Base
        tool_name "retry_failure"
        description "Re-enqueue one failed job onto its original queue (the failure record " \
          "is kept and stamped retried_at). Set remove: true to delete the record instead. " \
          "Pass expected_failure_id from the record you inspected (expected_failed_at for " \
          "records without one) — the call aborts if the index no longer points at that job. " \
          "Records already stamped retried_at are refused unless allow_retried: true."
        input_schema(
          properties: {
            index: {type: "integer", minimum: 0},
            remove: {type: "boolean", default: false, description: "Delete the failure record after re-enqueueing"},
            expected_failure_id: {type: "string", description: "failure_id of the record you inspected; exact match, preferred over expected_failed_at"},
            expected_failed_at: {type: "string", description: "failed_at of the record you inspected; use it when the record has no failure_id — indexes shift on removals"},
            expected_class: {type: "string", description: "Job class of the record you inspected (`class` in list_failures)"},
            expected_queue: {type: "string", description: "Origin queue of the record you inspected (`queue` in list_failures) — not the failure queue"},
            allow_retried: {type: "boolean", default: false, description: "Re-enqueue even if the record was already retried (risk: duplicate job runs)"},
            queue: {type: "string", description: "Failure queue (only relevant with the redis_multi_queue backend; use the same value as in list_failures)"}
          },
          required: ["index"]
        )
        annotations(destructive_hint: true, idempotent_hint: false)

        def self.call(index:, server_context:, remove: false, queue: nil, allow_retried: false,
          expected_failure_id: nil, expected_failed_at: nil, expected_class: nil, expected_queue: nil, **)
          result = adapter(server_context).requeue_failure(
            index,
            remove: remove,
            queue: queue,
            allow_retried: allow_retried,
            expected_failure_id: expected_failure_id,
            expected_failed_at: expected_failed_at,
            expected_class: expected_class,
            expected_queue: expected_queue
          )
          record = result.failure
          payload = {
            retried: {index: record.index, class: record.job.class_name, queue: record.queue, failure_id: record.failure_id},
            record_removed: result.record_status == :removed,
            retried_at: result.retried_at,
            note: note_for(result.record_status, index)
          }
          payload[:previously_retried_at] = record.retried_at if record.retried_at
          success_response(payload, server_context)
        rescue Adapter::FailureOutOfRangeError, Adapter::FailureQueueError,
          Adapter::StaleFailureIndexError, Adapter::AlreadyRetriedError,
          Adapter::RequeueFailedError, ArgumentError => e
          error_response(e.message)
        end

        def self.note_for(record_status, index)
          case record_status
          when :removed
            "Failure record deleted; indexes above #{index} have shifted down by one — re-list before acting again."
          when :stamped
            "Failure record kept with retried_at stamp; indexes unchanged."
          else
            "Job re-enqueued, but the failure record changed concurrently and was left as is " \
              "(not stamped or removed) — re-list before acting again."
          end
        end
        private_class_method :note_for
      end
    end
  end
end
