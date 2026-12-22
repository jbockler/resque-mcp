# frozen_string_literal: true

require "test_helper"

module Resque
  module Mcp
    class ClearFailureTest < Minitest::Test
      include ResqueTestHelpers

      def setup
        reset_resque!
      end

      def teardown
        reset_resque!
      end

      def test_clears_the_record_and_warns_about_shifted_indexes
        seed_failure(args: [0])
        seed_failure(queue: "imports", klass: "ImportWorker", args: [812])
        id = failure_id_at(1)

        response = Tools::ClearFailure.call(failure_id: id, server_context: server_context)

        refute response.error?
        content = response.structured_content
        assert_equal({failure_id: id, index: 1, class: "ImportWorker", queue: "imports"}, content[:removed])
        assert_equal 1, content[:remaining_failures]
        assert_equal Tools::Base::RECORD_REMOVED_NOTE, content[:note]
        assert content.dig(:meta, :redis)
        assert_equal 1, Resque::Failure.count
        assert_equal 0, Resque.size("imports")
      end

      def test_reports_retried_at_when_the_job_was_already_retried
        seed_failure
        id = failure_id_at(0)
        retried_at = Adapter.new.requeue_failure(id).retried_at

        response = Tools::ClearFailure.call(failure_id: id, server_context: server_context)

        assert_equal retried_at, response.structured_content.dig(:removed, :retried_at)
      end

      def test_unknown_failure_id_returns_error
        seed_failure

        response = Tools::ClearFailure.call(failure_id: "nope", server_context: server_context)

        assert response.error?
        assert_includes response.content.first[:text], "No failure with failure_id \"nope\""
        assert_equal 1, Resque::Failure.count
      end

      def test_multi_queue_backend_without_queue_returns_error_naming_queues
        Resque::Failure.backend = Resque::Failure::RedisMultiQueue
        seed_failure(queue: "alpha")

        response = Tools::ClearFailure.call(failure_id: "x", server_context: server_context)

        assert response.error?
        assert_includes response.content.first[:text], "alpha_failed"
      end

      def test_every_adapter_error_becomes_an_error_response
        [
          Adapter::FailureNotFoundError.new("f-1", "failed"),
          Adapter::UnsupportedFailureBackendError.new(Object),
          Adapter::FailureQueueRequiredError.new(["alpha_failed"]),
          Adapter::UnknownFailureQueueError.new("x", ["alpha_failed"]),
          Adapter::ConcurrentChangeError.new("f-1"),
          Adapter::FailureInterruptedError.new("f-1", Redis::CannotConnectError.new("down"),
            action: "clearing", outcome: :maybe_removed),
          ArgumentError.new("bad")
        ].each do |error|
          adapter = Object.new
          adapter.define_singleton_method(:remove_failure) { |*, **| raise error }

          response = Tools::ClearFailure.call(failure_id: "f-1", server_context: server_context(adapter: adapter))

          assert response.error?, error.class.name
          assert_equal error.message, response.content.first[:text]
        end
      end

      def test_long_error_messages_are_truncated
        adapter = Object.new
        adapter.define_singleton_method(:remove_failure) { |*, **| raise ArgumentError, "x" * 5000 }

        response = Tools::ClearFailure.call(failure_id: "f-1", server_context: server_context(adapter: adapter))

        assert response.error?
        assert response.content.first[:text].end_with?("(truncated)")
        assert_operator response.content.first[:text].length, :<, Tools::Base::ERROR_MESSAGE_MAX + 20
      end

      def test_forwards_every_argument_to_the_adapter
        received = nil
        failure = Models::Failure.new(index: 3, failed_at: "t", queue: "default", exception: "E", error: "e",
          backtrace: [], worker: "w", retried_at: nil, failure_id: "f-1",
          job: Models::Job.new(class_name: "FailingJob", args: []))
        adapter = Object.new
        adapter.define_singleton_method(:remove_failure) do |*args, **kwargs|
          received = [args, kwargs]
          Models::Removal.new(failure: failure, remaining_failures: nil)
        end
        adapter.define_singleton_method(:redis_identifier) { "redis://stub" }

        response = Tools::ClearFailure.call(failure_id: "f-1", index: 4, queue: "failed",
          server_context: server_context(adapter: adapter))

        assert_equal [["f-1"], {index: 4, queue: "failed"}], received
        assert_nil response.structured_content[:remaining_failures]
      end

      def test_tolerates_unexpected_arguments
        seed_failure

        response = Tools::ClearFailure.call(failure_id: failure_id_at(0), remove: true, server_context: server_context)

        refute response.error?
        assert_equal 0, Resque::Failure.count
      end

      private

      def server_context(adapter: Adapter.new)
        {adapter: adapter, environment: "test"}
      end
    end
  end
end
