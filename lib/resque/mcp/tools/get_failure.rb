# frozen_string_literal: true

module Resque
  module Mcp
    module Tools
      class GetFailure < Base
        tool_name "get_failure"
        description "Full detail for one failed job by list index (as returned by " \
          "list_failures — indexes shift when failures are removed): complete args, " \
          "exception, backtrace (#{BACKTRACE_DEFAULT_FRAMES} frames, up to #{BACKTRACE_MAX_FRAMES} " \
          "via backtrace_limit), worker that failed it."
        input_schema(
          properties: {
            index: {type: "integer", minimum: 0},
            queue: {type: "string", description: "Failure queue (only relevant with the redis_multi_queue backend; use the same value as in list_failures)"},
            backtrace_limit: {
              type: "integer", default: BACKTRACE_DEFAULT_FRAMES, minimum: 1,
              description: "Backtrace frames to return. Raise it when backtrace_omitted is above 0 and the " \
                "frames shown end inside library code before reaching the application."
            }
          },
          required: ["index"]
        )
        annotations(read_only_hint: true)

        def self.call(index:, server_context:, queue: nil, backtrace_limit: BACKTRACE_DEFAULT_FRAMES, **)
          record = adapter(server_context).failure(index, queue: queue)
          backtrace, omitted = capped_backtrace(record.backtrace, backtrace_limit)
          success_response({
            index: record.index,
            failed_at: record.failed_at,
            queue: record.queue,
            class: record.job.class_name,
            args: full_args(record.job),
            exception: record.exception,
            error: record.error,
            backtrace: backtrace,
            backtrace_omitted: omitted,
            worker: record.worker,
            retried_at: record.retried_at,
            failure_id: record.failure_id
          }, server_context)
        rescue Adapter::FailureOutOfRangeError, Adapter::FailureQueueError, ArgumentError => e
          error_response(e.message)
        end
      end
    end
  end
end
