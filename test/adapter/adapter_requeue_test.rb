# frozen_string_literal: true

require "test_helper"

module Resque
  module Mcp
    class InlineRaisingJob
      def self.perform(*)
        raise "inline boom"
      end
    end

    class AdapterRequeueTest < Minitest::Test
      include ResqueTestHelpers

      def setup
        reset_resque!
        @adapter = Adapter.new
      end

      def test_requeue_stamps_retried_at_and_reenqueues_the_job
        seed_failure(queue: "imports", klass: "ImportWorker", args: [812])

        result = @adapter.requeue_failure(0)

        assert_equal :stamped, result.record_status
        assert_equal 0, result.failure.index
        assert_equal "ImportWorker", result.failure.job.class_name
        assert_equal "imports", result.failure.queue
        assert_nil result.failure.retried_at
        assert_equal 1, Resque::Failure.count, "the record must be kept"
        assert_equal result.retried_at, Resque::Failure.all(0, 1)["retried_at"]
        assert_equal({"class" => "ImportWorker", "args" => [812]}, Resque.peek("imports"))
      end

      def test_remove_reenqueues_deletes_the_record_and_shifts_indexes_above
        seed_failure(args: [0])
        seed_failure(queue: "imports", klass: "ImportWorker", args: [1])
        seed_failure(args: [2])

        result = @adapter.requeue_failure(1, remove: true)

        assert_equal :removed, result.record_status
        assert_nil result.retried_at
        assert_equal "ImportWorker", result.failure.job.class_name
        assert_equal [[0], [2]], remaining_failure_args
        assert_equal({"class" => "ImportWorker", "args" => [1]}, Resque.peek("imports"))
      end

      def test_out_of_range_index_raises_with_current_count
        seed_failure

        error = assert_raises(Adapter::FailureOutOfRangeError) { @adapter.requeue_failure(7) }

        assert_includes error.message, "count: 1"
        assert_equal 0, Resque.size("default")
      end

      def test_stale_failed_at_fingerprint_aborts_without_writing
        3.times { seed_failure(klass: "JobA") }
        (0..2).each { |i| set_failure_field(i, "failed_at", "2026/07/17 10:00:0#{i} UTC") }
        inspected = @adapter.failure(1)
        Resque::Failure.remove(0)

        error = assert_raises(Adapter::StaleFailureIndexError) do
          @adapter.requeue_failure(1, expected_failed_at: inspected.failed_at)
        end

        assert_includes error.message, "2026/07/17 10:00:02 UTC"
        assert_nothing_written
      end

      def test_failure_id_fingerprint_catches_a_same_second_neighbor
        3.times { seed_failure(klass: "JobA") }
        (0..2).each { |i| set_failure_field(i, "failed_at", "2026/07/17 10:00:00 UTC") }
        inspected = @adapter.failure(1)
        Resque::Failure.remove(0)

        assert_raises(Adapter::StaleFailureIndexError) do
          @adapter.requeue_failure(1, expected_failure_id: inspected.failure_id,
            expected_failed_at: inspected.failed_at)
        end
        assert_nothing_written
      end

      def test_expected_failure_id_refuses_a_record_without_one
        seed_failure
        set_failure_field(0, "failure_id", nil)

        assert_raises(Adapter::StaleFailureIndexError) do
          @adapter.requeue_failure(0, expected_failure_id: "6f1c0a2e-0000-4000-8000-000000000000")
        end
      end

      def test_class_and_queue_alone_cannot_catch_a_shifted_neighbor
        3.times { seed_failure(klass: "JobA") }
        Resque::Failure.remove(0)

        @adapter.requeue_failure(1, expected_class: "JobA", expected_queue: "default")

        assert_equal 1, Resque.size("default")
      end

      def test_matching_fingerprint_proceeds
        seed_failure(queue: "imports", klass: "ImportWorker")
        record = @adapter.failure(0)

        @adapter.requeue_failure(0,
          expected_failure_id: record.failure_id,
          expected_failed_at: record.failed_at,
          expected_class: "ImportWorker",
          expected_queue: "imports")

        assert_equal 1, Resque.size("imports")
      end

      def test_mismatched_expected_class_aborts
        seed_failure(klass: "JobA")

        assert_raises(Adapter::StaleFailureIndexError) do
          @adapter.requeue_failure(0, expected_class: "JobB")
        end
        assert_equal 0, Resque.size("default")
      end

      def test_wrong_failure_queue_name_on_default_backend_raises
        seed_failure

        assert_raises(ArgumentError) { @adapter.requeue_failure(0, queue: "default_failed") }
      end

      def test_already_retried_record_is_refused_unless_allowed
        seed_failure
        first = @adapter.requeue_failure(0)

        error = assert_raises(Adapter::AlreadyRetriedError) { @adapter.requeue_failure(0) }
        assert_includes error.message, first.retried_at
        assert_equal 1, Resque.size("default")

        again = @adapter.requeue_failure(0, allow_retried: true)
        assert_equal first.retried_at, again.failure.retried_at
        assert_equal 2, Resque.size("default")
      end

      def test_record_without_origin_queue_raises_and_is_left_unchanged
        seed_failure(queue: nil)

        error = assert_raises(Adapter::RequeueFailedError) { @adapter.requeue_failure(0) }

        assert_includes error.message, "Resque::NoQueueError"
        assert_nil Resque::Failure.all(0, 1)["retried_at"]
      end

      def test_inline_job_raising_leaves_the_record_unchanged
        seed_failure(klass: "Resque::Mcp::InlineRaisingJob")
        Resque.inline = true

        error = assert_raises(Adapter::RequeueFailedError) { @adapter.requeue_failure(0) }

        assert_includes error.message, "inline boom"
        assert_nil Resque::Failure.all(0, 1)["retried_at"]
      ensure
        Resque.inline = false
      end

      def test_concurrent_shift_after_enqueue_leaves_every_record_unstamped
        3.times { |i| seed_failure(args: [i]) }

        result = racing_adapter { Resque::Failure.remove(0) }.requeue_failure(1)

        assert_equal :unchanged, result.record_status
        assert_nil result.retried_at
        assert_equal({"class" => "FailingJob", "args" => [1]}, Resque.peek("default"))
        assert Resque::Failure.all(0, 2).none? { |item| item["retried_at"] }
      end

      def test_concurrent_shift_before_remove_still_deletes_the_verified_record
        3.times { |i| seed_failure(args: [i]) }

        result = racing_adapter { Resque::Failure.remove(0) }.requeue_failure(1, remove: true)

        assert_equal :removed, result.record_status
        assert_equal [[2]], remaining_failure_args
      end

      def test_record_removed_concurrently_reports_unchanged_on_remove
        2.times { |i| seed_failure(args: [i]) }

        result = racing_adapter { Resque::Failure.remove(1) }.requeue_failure(1, remove: true)

        assert_equal :unchanged, result.record_status
        assert_equal [[0]], remaining_failure_args
        assert_equal 1, Resque.size("default")
      end

      private

      def remaining_failure_args
        (0...Resque::Failure.count).map { |i| @adapter.failure(i).job.filtered_args }
      end

      def assert_nothing_written
        assert_equal 0, Resque.size("default"), "no job may be enqueued"
        assert (0...Resque::Failure.count).none? { |i| Resque::Failure.all(i, 1)["retried_at"] },
          "no record may be stamped"
      end

      # Adapter whose Job.create first runs +interleaved+, simulating another
      # client changing the failed list between verification and the write.
      def racing_adapter(&interleaved)
        job = Class.new do
          define_singleton_method(:create) do |*args|
            interleaved.call
            Resque::Job.create(*args)
          end
        end
        shim = Module.new do
          %i[redis decode encode].each do |name|
            define_singleton_method(name) { |*args| Resque.public_send(name, *args) }
          end
        end
        shim.const_set(:Failure, Resque::Failure)
        shim.const_set(:Job, job)
        Adapter.new(resque: shim)
      end
    end

    class AdapterMultiQueueRequeueTest < Minitest::Test
      include ResqueTestHelpers

      def setup
        reset_resque!
        Resque::Failure.backend = Resque::Failure::RedisMultiQueue
        @adapter = Adapter.new
      end

      def teardown
        Resque::Failure.backend = Resque::Failure::Redis
      end

      def test_requeue_without_queue_raises_naming_the_failure_queues
        seed_failure(queue: "alpha")

        error = assert_raises(Adapter::FailureQueueRequiredError) do
          @adapter.requeue_failure(0)
        end
        assert_includes error.message, "alpha_failed"
      end

      def test_requeue_with_queue_acts_on_that_failure_queue_only
        seed_failure(queue: "alpha", klass: "AlphaJob")
        seed_failure(queue: "beta", klass: "BetaJob")

        @adapter.requeue_failure(0, queue: "alpha_failed", remove: true)

        assert_equal 0, Resque::Failure.count("alpha_failed")
        assert_equal 1, Resque::Failure.count("beta_failed")
        assert_equal({"class" => "AlphaJob", "args" => []}, Resque.peek("alpha"))
        assert_equal 0, Resque.size("beta")
      end

      def test_requeue_stamps_the_record_in_its_failure_queue
        seed_failure(queue: "alpha", klass: "AlphaJob")

        result = @adapter.requeue_failure(0, queue: "alpha_failed")

        assert_equal :stamped, result.record_status
        assert_equal result.retried_at, Resque::Failure.all(0, 1, "alpha_failed")["retried_at"]
      end

      def test_queue_naming_a_job_queue_is_refused_without_touching_it
        seed_failure(queue: "alpha")
        seed_jobs("imports", "ImportWorker", args: [812])

        error = assert_raises(Adapter::UnknownFailureQueueError) do
          @adapter.requeue_failure(0, queue: "queue:imports")
        end

        assert_includes error.message, "alpha_failed"
        assert_equal({"class" => "ImportWorker", "args" => [812]}, Resque.peek("imports"))
      end

      def test_read_failure_tools_refuse_an_unknown_failure_queue_too
        seed_failure(queue: "alpha")

        assert_raises(Adapter::UnknownFailureQueueError) { @adapter.failures(offset: 0, limit: 5, queue: "nope") }
        assert_raises(Adapter::UnknownFailureQueueError) { @adapter.failure(0, queue: "nope") }
      end
    end
  end
end
