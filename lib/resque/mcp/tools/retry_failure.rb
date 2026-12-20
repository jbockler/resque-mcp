# frozen_string_literal: true

module Resque
  module Mcp
    module Tools
      class RetryFailure < Base
        tool_name "retry_failure"
        description "Re-enqueue one failed job onto its original queue. The failure is addressed by " \
          "its failure_id from list_failures/get_failure, so a list that shifted meanwhile can never " \
          "retry the wrong job; index is only a lookup hint. The record is kept and stamped " \
          "retried_at; remove: true deletes it instead. Records already stamped retried_at are " \
          "refused unless allow_retried: true. Failures without a failure_id cannot be retried here."
        input_schema(
          properties: {
            failure_id: {type: "string", minLength: 1, description: "failure_id of the record, from list_failures or get_failure"},
            index: {type: "integer", minimum: 0, description: "The record's index from list_failures; only a hint to find it faster"},
            remove: {type: "boolean", default: false, description: "Delete the failure record after re-enqueueing"},
            allow_retried: {type: "boolean", default: false, description: "Re-enqueue even if the record was already retried (risk: duplicate job runs)"},
            queue: {type: "string", description: "Failure queue (only relevant with the redis_multi_queue backend; use the same value as in list_failures)"}
          },
          required: ["failure_id"]
        )
        annotations(destructive_hint: true, idempotent_hint: false)

        def self.call(failure_id:, server_context:, index: nil, remove: false, queue: nil, allow_retried: false, **)
          result = adapter(server_context).requeue_failure(
            failure_id,
            index: index,
            remove: remove,
            queue: queue,
            allow_retried: allow_retried
          )
          record = result.failure
          payload = {
            retried: {failure_id: record.failure_id, index: record.index, class: record.job.class_name, queue: record.queue},
            record_removed: result.record_status == :removed,
            retried_at: result.retried_at,
            note: NOTES.fetch(result.record_status)
          }
          payload[:previously_retried_at] = record.retried_at if record.retried_at
          success_response(payload, server_context)
        rescue Adapter::FailureNotFoundError, Adapter::FailureQueueError,
          Adapter::UnsupportedFailureBackendError, Adapter::AlreadyRetriedError,
          Adapter::ConcurrentChangeError, Adapter::RequeueFailedError,
          Adapter::RequeueInterruptedError, ArgumentError => e
          error_response(truncate_text(e.message, ERROR_MESSAGE_MAX))
        end

        NOTES = {
          stamped: "Failure record kept with retried_at stamp; indexes unchanged.",
          removed: "Failure record deleted; failures after it moved down by one index — " \
            "re-list before using indexes again.",
          not_removed: "The job was enqueued, but the failure record changed concurrently and was " \
            "not deleted. Do not resend this call; re-list to see the record.",
          remove_failed: "The job was enqueued, but deleting the failure record failed; it keeps its " \
            "retried_at stamp. Do not resend this call; re-list to see the record."
        }.freeze
      end
    end
  end
end
