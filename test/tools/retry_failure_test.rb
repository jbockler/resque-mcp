# frozen_string_literal: true

require "test_helper"

module Resque
  module Mcp
    class RetryFailureTest < Minitest::Test
      include ResqueTestHelpers

      def setup
        reset_resque!
      end

      def teardown
        reset_resque!
      end

      def test_retries_the_record_and_reports_it_kept
        seed_failure(queue: "imports", klass: "ImportWorker", args: [812])
        id = failure_id_at(0)

        response = Tools::RetryFailure.call(failure_id: id, server_context: server_context)

        refute response.error?
        content = response.structured_content
        assert_equal({failure_id: id, index: 0, class: "ImportWorker", queue: "imports"}, content[:retried])
        assert_equal false, content[:record_removed]
        assert_equal Resque::Failure.all(0, 1)["retried_at"], content[:retried_at]
        refute content.key?(:previously_retried_at)
        assert_includes content[:note], "kept"
        assert content.dig(:meta, :redis)
        assert_equal({"class" => "ImportWorker", "args" => [812]}, Resque.peek("imports"))
      end

      def test_retries_the_addressed_record_after_the_list_shifted
        3.times { |i| seed_failure(args: [i]) }
        id = failure_id_at(1)
        Resque::Failure.remove(0)

        response = Tools::RetryFailure.call(failure_id: id, index: 1, server_context: server_context)

        refute response.error?
        assert_equal 0, response.structured_content.dig(:retried, :index)
        assert_equal({"class" => "FailingJob", "args" => [1]}, Resque.peek("default"))
      end

      def test_remove_deletes_the_record_and_the_note_warns_about_shifted_indexes
        seed_failure

        response = Tools::RetryFailure.call(failure_id: failure_id_at(0), remove: true, server_context: server_context)

        refute response.error?
        content = response.structured_content
        assert_equal true, content[:record_removed]
        assert_includes content[:note], "moved down by one index"
        assert_equal 0, Resque::Failure.count
      end

      def test_notes_for_a_record_not_deleted_tell_the_client_not_to_resend
        {not_removed: "changed or deleted concurrently", remove_failed: "deleting the failure record failed"}.each do |status, text|
          response = Tools::RetryFailure.call(failure_id: "f-1", remove: true,
            server_context: server_context(adapter: stub_adapter(status)))

          refute response.error?
          content = response.structured_content
          assert_equal false, content[:record_removed]
          assert_includes content[:note], text
          assert_includes content[:note], "Do not resend"
        end
      end

      def test_unknown_failure_id_returns_error
        seed_failure

        response = Tools::RetryFailure.call(failure_id: "nope", server_context: server_context)

        assert response.error?
        assert_includes response.content.first[:text], "No failure with failure_id \"nope\""
        assert_equal 0, Resque.size("default")
      end

      def test_already_retried_record_returns_error_unless_allowed
        seed_failure
        id = failure_id_at(0)
        Tools::RetryFailure.call(failure_id: id, server_context: server_context)
        first_stamp = Resque::Failure.all(0, 1)["retried_at"]

        refused = Tools::RetryFailure.call(failure_id: id, server_context: server_context)
        assert refused.error?
        assert_includes refused.content.first[:text], "allow_retried"

        allowed = Tools::RetryFailure.call(failure_id: id, allow_retried: true, server_context: server_context)
        refute allowed.error?
        assert_equal first_stamp, allowed.structured_content[:previously_retried_at]
        assert_equal 2, Resque.size("default")
      end

      def test_unenqueueable_record_returns_error
        seed_failure(queue: nil)

        response = Tools::RetryFailure.call(failure_id: failure_id_at(0), server_context: server_context)

        assert response.error?
        assert_includes response.content.first[:text], "left unchanged"
      end

      def test_long_job_error_is_truncated
        seed_failure(klass: "Resque::Mcp::LoudInlineJob")
        Resque.inline = true

        response = Tools::RetryFailure.call(failure_id: failure_id_at(0), server_context: server_context)

        assert response.error?
        text = response.content.first[:text]
        assert_operator text.length, :<, Tools::Base::ERROR_MESSAGE_MAX + 20
        assert text.end_with?("(truncated)")
      ensure
        Resque.inline = false
      end

      def test_wrong_failure_queue_on_default_backend_returns_error
        seed_failure

        response = Tools::RetryFailure.call(failure_id: failure_id_at(0), queue: "default_failed",
          server_context: server_context)

        assert response.error?
        assert_includes response.content.first[:text], "omit queue"
      end

      def test_multi_queue_backend_without_queue_returns_error_naming_queues
        Resque::Failure.backend = Resque::Failure::RedisMultiQueue
        seed_failure(queue: "alpha")

        response = Tools::RetryFailure.call(failure_id: "x", server_context: server_context)

        assert response.error?
        assert_includes response.content.first[:text], "alpha_failed"
      end

      def test_multi_queue_backend_with_unknown_queue_returns_error
        Resque::Failure.backend = Resque::Failure::RedisMultiQueue
        seed_failure(queue: "alpha")

        response = Tools::RetryFailure.call(failure_id: "x", queue: "queue:alpha", server_context: server_context)

        assert response.error?
        assert_includes response.content.first[:text], "Unknown failure queue"
      end

      def test_unsupported_backend_returns_error
        Resque::Failure.backend = Class.new(Resque::Failure::Base)

        response = Tools::RetryFailure.call(failure_id: "x", server_context: server_context)

        assert response.error?
        assert_includes response.content.first[:text], "failure backend"
      end

      def test_every_adapter_error_becomes_an_error_response
        [
          Adapter::FailureNotFoundError.new("f-1", "failed"),
          Adapter::UnsupportedFailureBackendError.new(Object),
          Adapter::FailureQueueRequiredError.new(["alpha_failed"]),
          Adapter::AlreadyRetriedError.new("f-1", "then"),
          Adapter::ConcurrentChangeError.new("f-1"),
          Adapter::RequeueFailedError.new("f-1", RuntimeError.new("boom"), restored: true),
          Adapter::FailureInterruptedError.new("f-1", Redis::CannotConnectError.new("down"), action: "retrying", outcome: :unchanged),
          ArgumentError.new("bad")
        ].each do |error|
          adapter = Object.new
          adapter.define_singleton_method(:requeue_failure) { |*, **| raise error }

          response = Tools::RetryFailure.call(failure_id: "f-1", server_context: server_context(adapter: adapter))

          assert response.error?, error.class.name
          assert_equal error.message, response.content.first[:text]
        end
      end

      def test_forwards_every_argument_to_the_adapter
        received = nil
        adapter = stub_adapter(:removed) { |args, kwargs| received = [args, kwargs] }

        Tools::RetryFailure.call(failure_id: "f-1", index: 4, remove: true, queue: "failed", allow_retried: true,
          server_context: server_context(adapter: adapter))

        assert_equal [["f-1"], {index: 4, remove: true, queue: "failed", allow_retried: true}], received
      end

      def test_tolerates_unexpected_arguments
        seed_failure

        response = Tools::RetryFailure.call(failure_id: failure_id_at(0), verbose: true, server_context: server_context)

        refute response.error?
      end

      private

      def server_context(adapter: Adapter.new)
        {adapter: adapter, environment: "test"}
      end

      def stub_adapter(record_status, &on_call)
        failure = Models::Failure.new(index: 3, failed_at: "t", queue: "default", exception: "E", error: "e",
          backtrace: [], worker: "w", retried_at: nil, failure_id: "f-1",
          job: Models::Job.new(class_name: "FailingJob", args: []))
        result = Models::Requeue.new(failure: failure, record_status: record_status, retried_at: "now")
        adapter = Object.new
        adapter.define_singleton_method(:requeue_failure) do |*args, **kwargs|
          on_call&.call(args, kwargs)
          result
        end
        adapter.define_singleton_method(:redis_identifier) { "redis://stub" }
        adapter
      end
    end

    class LoudInlineJob
      def self.perform(*)
        raise "x" * 5000
      end
    end
  end
end
