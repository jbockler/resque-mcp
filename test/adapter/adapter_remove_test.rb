# frozen_string_literal: true

require "test_helper"

module Resque
  module Mcp
    class AdapterRemoveTest < Minitest::Test
      include ResqueTestHelpers
      include RacingAdapterHelpers

      def setup
        reset_resque!
        @adapter = Adapter.new
      end

      def test_removes_only_the_addressed_record_and_leaves_neighbors_byte_identical
        4.times { |i| seed_failure(args: [i]) }
        before = raw_failures

        result = @adapter.remove_failure(failure_id_at(2))

        assert_equal 2, result.failure.index
        assert_equal [2], result.failure.job.filtered_args
        assert_equal 3, result.remaining_failures
        assert_equal before.values_at(0, 1, 3), raw_failures
        assert_equal 0, Resque.size("default"), "clearing must not enqueue"
      end

      def test_already_retried_records_can_be_cleared
        seed_failure
        id = failure_id_at(0)
        @adapter.requeue_failure(id)

        result = @adapter.remove_failure(id)

        refute_nil result.failure.retried_at
        assert_equal 0, Resque::Failure.count
      end

      def test_a_correct_hint_reads_one_record_without_scanning
        3.times { |i| seed_failure(args: [i]) }
        adapter = racing_adapter(before: :lrange) { flunk "a correct hint must not scan" }

        assert_equal 1, adapter.remove_failure(failure_id_at(1), index: 1).failure.index
      end

      def test_a_stale_hint_falls_back_to_a_scan
        3.times { |i| seed_failure(args: [i]) }
        id = failure_id_at(2)
        Resque::Failure.remove(0)

        result = @adapter.remove_failure(id, index: 2)

        assert_equal 1, result.failure.index
        assert_equal [[1]], remaining_failure_args
      end

      def test_unknown_failure_id_raises_not_found_and_removes_nothing
        seed_failure

        assert_raises(Adapter::FailureNotFoundError) { @adapter.remove_failure("nope") }
        assert_equal 1, Resque::Failure.count
      end

      def test_record_without_failure_id_cannot_be_addressed
        Resque::Failure.generate_failure_ids = false
        seed_failure

        assert_raises(Adapter::FailureNotFoundError) { @adapter.remove_failure("anything") }
        assert_equal 1, Resque::Failure.count
      end

      def test_failure_id_must_be_a_non_empty_string
        seed_failure

        assert_raises(ArgumentError) { @adapter.remove_failure("") }
        assert_raises(ArgumentError) { @adapter.remove_failure(nil) }
        assert_raises(ArgumentError) { @adapter.remove_failure(0) }
        assert_equal 1, Resque::Failure.count
      end

      def test_deletion_sentinels_and_corrupt_records_are_skipped
        seed_failure(args: [0])
        id = failure_id_at(0)
        Resque.redis.rpush(:failed, "")
        Resque.redis.rpush(:failed, "not json")

        @adapter.remove_failure(id)

        assert_equal ["", "not json"], raw_failures
      end

      def test_concurrent_removal_before_the_delete_raises_not_found
        2.times { |i| seed_failure(args: [i]) }
        id = failure_id_at(1)
        adapter = racing_adapter(before: :multi) { Resque::Failure.remove(1) }

        assert_raises(Adapter::FailureNotFoundError) { adapter.remove_failure(id) }

        assert_equal [[0]], remaining_failure_args
      end

      def test_concurrent_resque_web_delete_is_not_undone
        2.times { |i| seed_failure(args: [i]) }
        id = failure_id_at(1)
        adapter = racing_adapter(before: :multi) { Resque.redis.lset(:failed, 1, "") }

        assert_raises(Adapter::FailureNotFoundError) { adapter.remove_failure(id) }

        Resque.redis.lrem(:failed, 1, "")
        assert_equal [[0]], remaining_failure_args
      end

      def test_concurrent_retry_stamping_the_record_is_resolved_and_the_stamped_record_removed
        2.times { |i| seed_failure(args: [i]) }
        id = failure_id_at(1)
        adapter = racing_adapter(before: :multi) { Adapter.new.requeue_failure(id) }

        result = adapter.remove_failure(id)

        refute_nil result.failure.retried_at
        assert_equal [[0]], remaining_failure_args
        assert_equal 1, Resque.size("default")
      end

      def test_a_record_changing_on_every_attempt_raises_concurrent_change
        seed_failure
        id = failure_id_at(0)
        n = 0
        racing = racing_adapter(before: :multi, nth: 1..) { set_failure_field(0, "error", "change #{n += 1}") }

        assert_raises(Adapter::ConcurrentChangeError) { racing.remove_failure(id) }

        assert_equal 1, Resque::Failure.count
      end

      def test_redis_error_before_the_delete_changes_nothing
        seed_failure
        adapter = racing_adapter(before: :lindex) { raise Redis::CannotConnectError, "down" }

        error = assert_raises(Adapter::FailureInterruptedError) { adapter.remove_failure(failure_id_at(0), index: 0) }

        assert_includes error.message, "while clearing"
        assert_includes error.message, "Nothing was changed"
        assert_equal 1, Resque::Failure.count
      end

      def test_redis_error_on_the_delete_says_to_re_list
        seed_failure
        adapter = racing_adapter(before: :multi) { raise Redis::CannotConnectError, "down" }

        error = assert_raises(Adapter::FailureInterruptedError) { adapter.remove_failure(failure_id_at(0)) }

        assert_includes error.message, "re-list to check"
      end

      def test_redis_error_reading_the_remaining_count_still_reports_the_removal
        2.times { seed_failure }
        adapter = racing_adapter(before: :llen, nth: 2) { raise Redis::CannotConnectError, "down" }

        result = adapter.remove_failure(failure_id_at(0))

        assert_nil result.remaining_failures
        assert_equal 1, Resque::Failure.count
      end

      def test_byte_identical_twins_lose_exactly_one_copy
        2.times { seed_failure }
        2.times do |i|
          set_failure_field(i, "failure_id", "twin")
          set_failure_field(i, "failed_at", "2026/07/17 10:00:00 UTC")
        end

        @adapter.remove_failure("twin")

        assert_equal 1, Resque::Failure.count
      end

      def test_a_scan_deletes_the_twin_it_reports
        4.times { |i| seed_failure(args: [i]) }
        make_twins(0, 3)

        result = @adapter.remove_failure("twin")

        assert_equal 3, result.failure.index
        assert_equal [["twin"], [1], [2]], remaining_failure_args
      end

      def test_a_hint_deletes_the_hinted_copy_when_an_older_twin_exists
        4.times { |i| seed_failure(args: [i]) }
        make_twins(0, 3)

        result = @adapter.remove_failure("twin", index: 3)

        assert_equal 3, result.failure.index
        assert_equal [["twin"], [1], [2]], remaining_failure_args
      end

      def test_a_hint_on_an_older_twin_reports_no_index
        4.times { |i| seed_failure(args: [i]) }
        make_twins(0, 3)

        result = @adapter.remove_failure("twin", index: 0)

        assert_nil result.failure.index
        assert_equal [["twin"], [1], [2]], remaining_failure_args
      end

      def test_a_hint_beyond_any_redis_index_falls_back_to_a_scan
        seed_failure
        adapter = racing_adapter(before: :lindex) { flunk "an out-of-range hint must not reach LINDEX" }

        result = adapter.remove_failure(failure_id_at(0), index: 2**63)

        assert_equal 0, result.failure.index
        assert_equal 0, Resque::Failure.count
      end

      def test_a_record_with_a_non_hash_payload_is_cleared_and_reported
        seed_failure
        set_failure_field(0, "payload", 5)

        result = @adapter.remove_failure(failure_id_at(0))

        assert_nil result.failure.job.class_name
        assert_equal 0, Resque::Failure.count
      end

      private

      def raw_failures
        Resque.redis.lrange(:failed, 0, -1)
      end

      def make_twins(*indexes)
        indexes.each do |i|
          set_failure_field(i, "failure_id", "twin")
          set_failure_field(i, "payload", {"class" => "FailingJob", "args" => ["twin"]})
          set_failure_field(i, "failed_at", "2026/07/17 10:00:00 UTC")
        end
      end

      def remaining_failure_args
        (0...Resque::Failure.count).map { |i| @adapter.failure(i).job.filtered_args }
      end
    end

    class AdapterRemoveBackendTest < Minitest::Test
      include ResqueTestHelpers

      def setup
        reset_resque!
        @adapter = Adapter.new
      end

      def teardown
        reset_resque!
      end

      def test_multi_queue_requires_a_queue_and_refuses_unknown_ones
        Resque::Failure.backend = Resque::Failure::RedisMultiQueue
        seed_failure(queue: "alpha")
        seed_jobs("imports", "ImportWorker")

        error = assert_raises(Adapter::FailureQueueRequiredError) { @adapter.remove_failure("x") }
        assert_includes error.message, "alpha_failed"
        assert_raises(Adapter::UnknownFailureQueueError) { @adapter.remove_failure("x", queue: "queue:imports") }
        assert_equal 1, Resque.size("imports")
      end

      def test_multi_queue_redis_error_listing_failure_queues_changes_nothing
        redis = MockRedis.new
        Resque.redis = redis
        Resque::Failure.backend = Resque::Failure::RedisMultiQueue
        seed_failure(queue: "alpha")
        redis.define_singleton_method(:smembers) { |*| raise Redis::CannotConnectError, "down" }

        error = assert_raises(Adapter::FailureInterruptedError) do
          @adapter.remove_failure("x", queue: "alpha_failed")
        end

        assert_includes error.message, "Nothing was changed"
        assert_equal 1, redis.llen("resque:alpha_failed")
      end

      def test_multi_queue_removes_from_the_named_failure_queue_only
        Resque::Failure.backend = Resque::Failure::RedisMultiQueue
        seed_failure(queue: "alpha")
        seed_failure(queue: "beta")

        result = @adapter.remove_failure(failure_id_at(0, "alpha_failed"), queue: "alpha_failed")

        assert_equal 0, result.remaining_failures
        assert_equal 0, Resque::Failure.count("alpha_failed")
        assert_equal 1, Resque::Failure.count("beta_failed")
      end

      def test_multiple_wrapping_multi_queue_gets_the_multi_queue_guards
        use_multiple(Resque::Failure::RedisMultiQueue)
        seed_failure(queue: "alpha")

        assert_raises(Adapter::FailureQueueRequiredError) { @adapter.remove_failure("x") }
        @adapter.remove_failure(failure_id_at(0, "alpha_failed"), queue: "alpha_failed")
        assert_equal 0, Resque::Failure.count("alpha_failed")
      end

      def test_multiple_wrapping_redis_works
        use_multiple(Resque::Failure::Redis)
        seed_failure

        @adapter.remove_failure(failure_id_at(0))

        assert_equal 0, Resque::Failure.count
      end

      def test_backend_subclasses_are_recognized
        Resque::Failure.backend = Class.new(Resque::Failure::Redis)
        seed_failure

        @adapter.remove_failure(failure_id_at(0))

        assert_equal 0, Resque::Failure.count
      end

      def test_backend_without_a_redis_list_is_refused_without_touching_the_list
        seed_failure
        id = failure_id_at(0)
        Resque::Failure.backend = Class.new(Resque::Failure::Base)

        assert_raises(Adapter::UnsupportedFailureBackendError) { @adapter.remove_failure(id) }

        assert_equal 1, Resque.redis.llen(:failed)
      end

      private

      def use_multiple(*classes)
        Resque::Failure::Multiple.classes = classes
        Resque::Failure.backend = Resque::Failure::Multiple
      end
    end
  end
end
