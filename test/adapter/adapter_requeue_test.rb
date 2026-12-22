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
      include RacingAdapterHelpers

      def setup
        reset_resque!
        @adapter = Adapter.new
      end

      def test_requeue_stamps_retried_at_and_reenqueues_the_job
        seed_failure(queue: "imports", klass: "ImportWorker", args: [812])

        result = @adapter.requeue_failure(failure_id_at(0))

        assert_equal :stamped, result.record_status
        assert_equal 0, result.failure.index
        assert_equal "ImportWorker", result.failure.job.class_name
        assert_equal "imports", result.failure.queue
        assert_nil result.failure.retried_at
        assert_equal 1, Resque::Failure.count, "the record must be kept"
        assert_equal result.retried_at, Resque::Failure.all(0, 1)["retried_at"]
        assert_equal({"class" => "ImportWorker", "args" => [812]}, Resque.peek("imports"))
      end

      def test_stamps_only_the_addressed_record_and_leaves_neighbors_byte_identical
        4.times { |i| seed_failure(args: [i]) }
        before = raw_failures

        result = @adapter.requeue_failure(failure_id_at(2))

        after = raw_failures
        assert_equal 2, result.failure.index
        assert_equal before.values_at(0, 1, 3), after.values_at(0, 1, 3)
        assert_equal result.retried_at, Resque.decode(after[2])["retried_at"]
        assert_equal({"class" => "FailingJob", "args" => [2]}, Resque.peek("default"))
      end

      def test_index_hint_is_used_and_a_stale_hint_falls_back_to_a_scan
        3.times { |i| seed_failure(args: [i]) }
        id = failure_id_at(2)

        assert_equal 2, @adapter.requeue_failure(id, index: 2).failure.index
        Resque::Failure.remove(0)
        assert_equal 1, @adapter.requeue_failure(id, index: 2, allow_retried: true).failure.index
        assert_equal [{"class" => "FailingJob", "args" => [2]}] * 2, Resque.peek("default", 0, 2)
      end

      def test_a_correct_hint_reads_one_record_without_scanning
        3.times { |i| seed_failure(args: [i]) }
        adapter = racing_adapter(before: :llen) { flunk "a correct hint must not scan" }

        assert_equal :stamped, adapter.requeue_failure(failure_id_at(1), index: 1).record_status
      end

      def test_scan_crosses_chunks_and_reports_where_the_record_was_found
        seed_failure(args: [:filler])
        template = Resque.redis.lindex(:failed, 0)
        Resque.redis.del(:failed)
        230.times do |i|
          Resque.redis.rpush(:failed, template.sub(failure_id_at_raw(template), "id-#{i}"))
        end

        result = @adapter.requeue_failure("id-105")

        assert_equal 105, result.failure.index
        assert_equal "id-105", Resque.decode(Resque.redis.lindex(:failed, 105))["failure_id"]
        refute_nil Resque.decode(Resque.redis.lindex(:failed, 105))["retried_at"]
      end

      def test_newest_record_wins_when_a_failure_id_repeats
        seed_failure(args: [:old])
        seed_failure(args: [:new])
        2.times { |i| set_failure_field(i, "failure_id", "trace-1") }

        result = @adapter.requeue_failure("trace-1")

        assert_equal 1, result.failure.index
        assert_equal({"class" => "FailingJob", "args" => ["new"]}, Resque.peek("default"))
      end

      def test_records_merely_mentioning_the_id_are_not_matched
        seed_failure(args: [:target])
        id = failure_id_at(0)
        seed_failure(args: [id])
        Resque.redis.rpush(:failed, %({"failure_id":#{Resque.encode(id)},"payload":))
        Resque.redis.rpush(:failed, "[#{Resque.encode(id)}]")

        result = @adapter.requeue_failure(id)

        assert_equal 0, result.failure.index
        assert_equal({"class" => "FailingJob", "args" => ["target"]}, Resque.peek("default"))
      end

      def test_remove_reenqueues_and_deletes_only_the_addressed_record
        seed_failure(args: [0])
        seed_failure(queue: "imports", klass: "ImportWorker", args: [1])
        seed_failure(args: [2])

        result = @adapter.requeue_failure(failure_id_at(1), remove: true)

        assert_equal :removed, result.record_status
        assert_equal "ImportWorker", result.failure.job.class_name
        assert_equal [[0], [2]], remaining_failure_args
        assert_equal({"class" => "ImportWorker", "args" => [1]}, Resque.peek("imports"))
      end

      def test_unknown_failure_id_raises_not_found_and_writes_nothing
        seed_failure

        error = assert_raises(Adapter::FailureNotFoundError) do
          @adapter.requeue_failure("6f1c0a2e-0000-4000-8000-000000000000")
        end

        assert_includes error.message, "Resque 3.1"
        assert_nothing_written
      end

      def test_record_without_failure_id_cannot_be_addressed
        Resque::Failure.generate_failure_ids = false
        seed_failure

        assert_nil failure_id_at(0)
        assert_raises(Adapter::FailureNotFoundError) { @adapter.requeue_failure("anything") }
        assert_nothing_written
      end

      def test_failure_id_must_be_a_non_empty_string
        seed_failure

        assert_raises(ArgumentError) { @adapter.requeue_failure("") }
        assert_raises(ArgumentError) { @adapter.requeue_failure(nil) }
        assert_raises(ArgumentError) { @adapter.requeue_failure(0) }
        assert_nothing_written
      end

      def test_deletion_sentinels_and_corrupt_records_are_skipped
        seed_failure(args: [0])
        Resque.redis.rpush(:failed, "")
        Resque.redis.rpush(:failed, "not json")
        Resque.redis.rpush(:failed, "[1, 2]")

        result = @adapter.requeue_failure(failure_id_at(0))

        assert_equal :stamped, result.record_status
        assert_raises(Adapter::FailureNotFoundError) { @adapter.requeue_failure("not json") }
      end

      def test_wrong_failure_queue_name_on_default_backend_raises
        seed_failure

        assert_raises(ArgumentError) { @adapter.requeue_failure(failure_id_at(0), queue: "default_failed") }
        assert_nothing_written
      end

      def test_already_retried_record_is_refused_unless_allowed
        seed_failure
        id = failure_id_at(0)
        first = @adapter.requeue_failure(id)

        error = assert_raises(Adapter::AlreadyRetriedError) { @adapter.requeue_failure(id) }
        assert_includes error.message, first.retried_at
        assert_equal 1, Resque.size("default")

        again = @adapter.requeue_failure(id, allow_retried: true)
        assert_equal :stamped, again.record_status
        assert_equal first.retried_at, again.failure.retried_at
        refute_nil Resque::Failure.all(0, 1)["retried_at"]
        assert_equal 2, Resque.size("default")
      end

      def test_record_without_origin_queue_raises_and_is_restored
        seed_failure(queue: nil)
        before = raw_failures

        error = assert_raises(Adapter::RequeueFailedError) { @adapter.requeue_failure(failure_id_at(0)) }

        assert_includes error.message, "Resque::NoQueueError"
        assert_includes error.message, "left unchanged"
        assert_equal before, raw_failures
      end

      def test_inline_job_raising_restores_the_record
        seed_failure(klass: "Resque::Mcp::InlineRaisingJob")
        before = raw_failures
        Resque.inline = true

        error = assert_raises(Adapter::RequeueFailedError) { @adapter.requeue_failure(failure_id_at(0)) }

        assert_includes error.message, "inline boom"
        refute_includes error.message, ".."
        assert_equal before, raw_failures
      ensure
        Resque.inline = false
      end

      def test_failed_enqueue_after_a_concurrent_change_reports_the_stamp_left_behind
        seed_failure(queue: nil)
        id = failure_id_at(0)
        adapter = racing_adapter(before: :multi, nth: 2) { set_failure_field(0, "error", "changed") }

        error = assert_raises(Adapter::RequeueFailedError) { adapter.requeue_failure(id) }

        assert_includes error.message, "allow_retried"
        refute_nil Resque::Failure.all(0, 1)["retried_at"]
      end

      def test_shift_before_the_claim_still_stamps_the_addressed_record
        3.times { |i| seed_failure(args: [i]) }
        id = failure_id_at(1)
        adapter = racing_adapter(before: :multi) { Resque::Failure.remove(0) }

        result = adapter.requeue_failure(id, index: 1)

        assert_equal :stamped, result.record_status
        assert_equal [[1], [2]], remaining_failure_args
        assert_equal [result.retried_at, nil], (0..1).map { |i| Resque::Failure.all(i, 1)["retried_at"] }
        assert_equal({"class" => "FailingJob", "args" => [1]}, Resque.peek("default"))
      end

      def test_resque_web_delete_in_flight_wins_and_nothing_is_enqueued
        2.times { |i| seed_failure(args: [i]) }
        id = failure_id_at(1)
        adapter = racing_adapter(before: :multi) { Resque.redis.lset(:failed, 1, "") }

        assert_raises(Adapter::FailureNotFoundError) { adapter.requeue_failure(id) }

        Resque.redis.lrem(:failed, 1, "")
        assert_equal [[0]], remaining_failure_args
        assert_equal 0, Resque.size("default")
      end

      def test_concurrent_resque_web_retry_wins_and_the_job_is_enqueued_once
        seed_failure
        id = failure_id_at(0)
        adapter = racing_adapter(before: :multi) { Resque::Failure.requeue(0) }

        assert_raises(Adapter::AlreadyRetriedError) { adapter.requeue_failure(id) }

        assert_equal 1, Resque.size("default")
      end

      def test_two_concurrent_retries_enqueue_the_job_once
        seed_failure
        id = failure_id_at(0)
        adapter = racing_adapter(before: :multi) { Adapter.new.requeue_failure(id) }

        assert_raises(Adapter::AlreadyRetriedError) { adapter.requeue_failure(id) }

        assert_equal 1, Resque.size("default")
        assert_equal 1, Resque::Failure.count
      end

      def test_two_concurrent_removes_enqueue_the_job_once
        2.times { |i| seed_failure(args: [i]) }
        id = failure_id_at(1)
        adapter = racing_adapter(before: :multi) { Adapter.new.requeue_failure(id, remove: true) }

        assert_raises(Adapter::FailureNotFoundError) { adapter.requeue_failure(id, remove: true) }

        assert_equal 1, Resque.size("default")
        assert_equal [[0]], remaining_failure_args
      end

      def test_record_removed_after_the_enqueue_reports_not_removed
        2.times { |i| seed_failure(args: [i]) }
        adapter = racing_adapter(before: :lrem) { Resque::Failure.remove(1) }

        result = adapter.requeue_failure(failure_id_at(1), remove: true)

        assert_equal :not_removed, result.record_status
        assert_equal [[0]], remaining_failure_args
        assert_equal 1, Resque.size("default")
      end

      def test_record_cleared_before_a_failed_enqueue_is_restored_says_it_was_deleted
        seed_failure(queue: nil)
        id = failure_id_at(0)
        adapter = racing_adapter(before: :multi, nth: 2) { Adapter.new.remove_failure(id) }

        error = assert_raises(Adapter::RequeueFailedError) { adapter.requeue_failure(id) }

        assert_includes error.message, "changed or deleted concurrently"
        assert_equal 0, Resque::Failure.count
      end

      def test_redis_error_on_the_delete_reports_remove_failed_without_raising
        seed_failure
        adapter = racing_adapter(before: :lrem) { raise Redis::CommandError, "ERR boom" }

        result = adapter.requeue_failure(failure_id_at(0), remove: true)

        assert_equal :remove_failed, result.record_status
        assert_equal 1, Resque.size("default")
        assert_equal result.retried_at, Resque::Failure.all(0, 1)["retried_at"]
      end

      def test_redis_error_before_the_claim_changes_nothing
        seed_failure
        adapter = racing_adapter(before: :llen) { raise Redis::CannotConnectError, "down" }

        error = assert_raises(Adapter::FailureInterruptedError) { adapter.requeue_failure(failure_id_at(0)) }

        assert_includes error.message, "Nothing was changed"
        assert_nothing_written
      end

      def test_redis_error_on_the_claim_enqueues_nothing
        seed_failure
        adapter = racing_adapter(before: :multi) { raise Redis::CannotConnectError, "down" }

        error = assert_raises(Adapter::FailureInterruptedError) { adapter.requeue_failure(failure_id_at(0)) }

        assert_includes error.message, "allow_retried"
        assert_equal 0, Resque.size("default")
      end

      def test_byte_identical_twins_lose_exactly_one_copy_on_remove
        2.times { seed_failure }
        2.times do |i|
          set_failure_field(i, "failure_id", "twin")
          set_failure_field(i, "failed_at", "2026/07/17 10:00:00 UTC")
        end
        assert_equal(*raw_failures)

        @adapter.requeue_failure("twin", remove: true)

        assert_equal 1, Resque::Failure.count
        assert_equal 1, Resque.size("default")
      end

      private

      def raw_failures
        Resque.redis.lrange(:failed, 0, -1)
      end

      def failure_id_at_raw(raw)
        Resque.decode(raw)["failure_id"]
      end

      def remaining_failure_args
        (0...Resque::Failure.count).map { |i| @adapter.failure(i).job.filtered_args }
      end

      def assert_nothing_written
        assert_equal 0, Resque.size("default"), "no job may be enqueued"
        assert (0...Resque::Failure.count).none? { |i| Resque::Failure.all(i, 1)["retried_at"] },
          "no record may be stamped"
      end
    end

    class AdapterRequeueBackendTest < Minitest::Test
      include ResqueTestHelpers

      def setup
        reset_resque!
        @adapter = Adapter.new
      end

      def teardown
        reset_resque!
      end

      def test_multi_queue_requires_a_queue_naming_the_failure_queues
        use_backend(Resque::Failure::RedisMultiQueue)
        seed_failure(queue: "alpha")

        error = assert_raises(Adapter::FailureQueueRequiredError) do
          @adapter.requeue_failure(failure_id_at(0, "alpha_failed"))
        end
        assert_includes error.message, "alpha_failed"
      end

      def test_multi_queue_redis_error_listing_failure_queues_enqueues_nothing
        redis = MockRedis.new
        Resque.redis = redis
        use_backend(Resque::Failure::RedisMultiQueue)
        seed_failure(queue: "alpha")
        redis.define_singleton_method(:smembers) { |*| raise Redis::CannotConnectError, "down" }

        error = assert_raises(Adapter::FailureInterruptedError) do
          @adapter.requeue_failure("x", queue: "alpha_failed")
        end

        assert_includes error.message, "Nothing was changed"
        assert_equal 0, Resque.size("alpha")
      end

      def test_multi_queue_acts_on_the_named_failure_queue_only
        use_backend(Resque::Failure::RedisMultiQueue)
        seed_failure(queue: "alpha", klass: "AlphaJob")
        seed_failure(queue: "beta", klass: "BetaJob")

        @adapter.requeue_failure(failure_id_at(0, "alpha_failed"), queue: "alpha_failed", remove: true)

        assert_equal 0, Resque::Failure.count("alpha_failed")
        assert_equal 1, Resque::Failure.count("beta_failed")
        assert_equal({"class" => "AlphaJob", "args" => []}, Resque.peek("alpha"))
        assert_equal 0, Resque.size("beta")
      end

      def test_multi_queue_stamps_the_record_in_its_failure_queue
        use_backend(Resque::Failure::RedisMultiQueue)
        seed_failure(queue: "alpha", klass: "AlphaJob")

        result = @adapter.requeue_failure(failure_id_at(0, "alpha_failed"), queue: "alpha_failed")

        assert_equal :stamped, result.record_status
        assert_equal result.retried_at, Resque::Failure.all(0, 1, "alpha_failed")["retried_at"]
      end

      def test_multi_queue_refuses_a_job_queue_without_touching_it
        use_backend(Resque::Failure::RedisMultiQueue)
        seed_failure(queue: "alpha")
        seed_jobs("imports", "ImportWorker", args: [812])

        error = assert_raises(Adapter::UnknownFailureQueueError) do
          @adapter.requeue_failure("x", queue: "queue:imports")
        end

        assert_includes error.message, "alpha_failed"
        assert_equal({"class" => "ImportWorker", "args" => [812]}, Resque.peek("imports"))
      end

      def test_read_failure_tools_refuse_an_unknown_failure_queue_too
        use_backend(Resque::Failure::RedisMultiQueue)
        seed_failure(queue: "alpha")

        assert_raises(Adapter::UnknownFailureQueueError) { @adapter.failures(offset: 0, limit: 5, queue: "nope") }
        assert_raises(Adapter::UnknownFailureQueueError) { @adapter.failure(0, queue: "nope") }
      end

      def test_multiple_wrapping_multi_queue_gets_the_multi_queue_guards
        use_multiple(Resque::Failure::RedisMultiQueue)
        seed_failure(queue: "alpha")
        Resque.redis.set("stat:processed", "7")

        assert_raises(Adapter::FailureQueueRequiredError) { @adapter.requeue_failure("x") }
        assert_raises(Adapter::UnknownFailureQueueError) { @adapter.requeue_failure("x", queue: "stat:processed") }
        assert_raises(Adapter::FailureQueueRequiredError) { @adapter.failures(offset: 0, limit: 5) }

        result = @adapter.requeue_failure(failure_id_at(0, "alpha_failed"), queue: "alpha_failed")
        assert_equal :stamped, result.record_status
      end

      def test_multiple_wrapping_redis_works
        use_multiple(Resque::Failure::Redis)
        seed_failure

        result = @adapter.requeue_failure(failure_id_at(0), remove: true)

        assert_equal :removed, result.record_status
        assert_equal 1, Resque.size("default")
      end

      def test_backend_subclasses_are_recognized
        use_backend(Class.new(Resque::Failure::RedisMultiQueue))
        seed_failure(queue: "alpha")
        assert_raises(Adapter::FailureQueueRequiredError) { @adapter.requeue_failure("x") }

        reset_resque!
        use_backend(Class.new(Resque::Failure::Redis))
        seed_failure

        assert_equal :stamped, @adapter.requeue_failure(failure_id_at(0)).record_status
      end

      def test_backend_without_a_redis_list_is_refused_without_touching_the_list
        foreign = Class.new(Resque::Failure::Base)
        seed_failure
        id = failure_id_at(0)
        use_backend(foreign)

        error = assert_raises(Adapter::UnsupportedFailureBackendError) { @adapter.requeue_failure(id) }

        assert_includes error.message, "redis_multi_queue"
        assert_nil Resque.decode(Resque.redis.lindex(:failed, 0))["retried_at"]
        assert_equal 0, Resque.size("default")
      end

      private

      def use_backend(backend)
        Resque::Failure.backend = backend
      end

      def use_multiple(*classes)
        Resque::Failure::Multiple.classes = classes
        Resque::Failure.backend = Resque::Failure::Multiple
      end
    end
  end
end
