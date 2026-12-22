# frozen_string_literal: true

module Resque
  module Mcp
    module Tools
      class ClearFailure < Base
        tool_name "clear_failure"
        description "Delete one failure record without re-enqueueing its job. The failure is addressed " \
          "by its failure_id from list_failures/get_failure, so a list that shifted meanwhile can never " \
          "delete the wrong record; index is only a lookup hint. Failures recorded after it move down " \
          "by one index. removed.index is null when an identical copy elsewhere in the list was deleted " \
          "instead; re-list before relying on indexes. removed.retried_at is set when the job had already been retried, i.e. re-enqueued. " \
          "Failures without a failure_id cannot be cleared here."
        input_schema(
          properties: {
            failure_id: {type: "string", minLength: 1, description: "failure_id of the record, from list_failures or get_failure"},
            index: {type: "integer", minimum: 0, description: "The record's index from list_failures; only a hint to find it faster"},
            queue: {type: "string", description: "Failure queue (only relevant with the redis_multi_queue backend; use the same value as in list_failures)"}
          },
          required: ["failure_id"]
        )
        annotations(destructive_hint: true, idempotent_hint: false)

        def self.call(failure_id:, server_context:, index: nil, queue: nil, **)
          result = adapter(server_context).remove_failure(failure_id, index: index, queue: queue)
          record = result.failure
          removed = {failure_id: record.failure_id, index: record.index, class: record.job.class_name, queue: record.queue}
          removed[:retried_at] = record.retried_at if record.retried_at
          success_response({
            removed: removed,
            remaining_failures: result.remaining_failures,
            note: RECORD_REMOVED_NOTE
          }, server_context)
        rescue Adapter::FailureNotFoundError, Adapter::FailureQueueError,
          Adapter::UnsupportedFailureBackendError, Adapter::ConcurrentChangeError,
          Adapter::FailureInterruptedError, ArgumentError => e
          error_response(truncate_text(e.message, ERROR_MESSAGE_MAX))
        end
      end
    end
  end
end
