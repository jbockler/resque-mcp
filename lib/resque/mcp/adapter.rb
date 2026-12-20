# frozen_string_literal: true

module Resque
  module Mcp
    # The only code in the gem that talks to Resque. Rails-free.
    class Adapter
      class UnknownQueueError < StandardError
        def initialize(queue, known_queues)
          known = known_queues.empty? ? "(none)" : known_queues.sort.join(", ")
          super("Unknown queue #{queue.inspect}. Known queues: #{known}")
        end
      end

      class FailureOutOfRangeError < StandardError
        def initialize(index, count)
          super("No failure at index #{index}. Current failure count: #{count}" \
            "#{" (valid indexes 0..#{count - 1})" if count > 0}.")
        end
      end

      class FailureQueueError < StandardError; end

      class FailureQueueRequiredError < FailureQueueError
        def initialize(known_queues)
          super("The redis_multi_queue failure backend is active — pass `queue` " \
            "with one of the failure queues: #{known_queues.sort.join(", ")}.")
        end
      end

      class UnknownFailureQueueError < FailureQueueError
        def initialize(queue, known_queues)
          known = known_queues.empty? ? "(none)" : known_queues.sort.join(", ")
          super("Unknown failure queue #{queue.inspect}. Failure queues: #{known}.")
        end
      end

      class StaleFailureIndexError < StandardError
        def initialize(index, item)
          super("Failure at index #{index} no longer matches the expected record — " \
            "found class #{item.dig("payload", "class").inspect}, " \
            "queue #{item["queue"].inspect}, failed_at #{item["failed_at"].inspect}, " \
            "failure_id #{item["failure_id"].inspect}. " \
            "Indexes shift on removals — re-list before acting again.")
        end
      end

      class AlreadyRetriedError < StandardError
        def initialize(index, retried_at)
          super("Failure at index #{index} was already retried at #{retried_at}; a job that " \
            "fails again gets a new failure record. Re-enqueueing it again risks a duplicate " \
            "job run — pass allow_retried: true only if that is intended.")
        end
      end

      class RequeueFailedError < StandardError
        def initialize(index, error)
          super("Re-enqueueing the failure at index #{index} raised #{error.class}: " \
            "#{error.message}. The failure record was left unchanged.")
        end
      end

      # Chunk size for the tail-backwards scan under a class_name filter.
      FILTER_SCAN_CHUNK = 100

      def initialize(resque: ::Resque)
        @resque = resque
      end

      # One queue_sizes snapshot, not Resque.info — info reruns the queue
      # sweep, letting pending disagree with queue_sizes in one response.
      def stats
        queue_sizes = @resque.queue_sizes
        {
          pending: queue_sizes.values.sum,
          processed: @resque::Stat[:processed],
          failed: @resque::Failure.count,
          queues: queue_sizes.size,
          workers: @resque.workers.size,
          working: @resque.working.size,
          queue_sizes: queue_sizes
        }
      end

      def queues
        @resque.queue_sizes
      end

      def queue_size(queue)
        ensure_known_queue!(queue)
        @resque.size(queue)
      end

      def peek(queue, offset:, limit:)
        ensure_known_queue!(queue)
        jobs = to_array(@resque.peek(queue, offset, limit)).map do |item|
          build_job(item, queue: queue)
        end
        {size: @resque.size(queue), jobs: jobs}
      end

      # Newest-first pagination over the failed list. `offset` counts raw
      # list positions back from the newest record; returned indexes are raw
      # list positions (what requeue/remove take). Failures are RPUSH'd so
      # index 0 is the OLDEST record, and Failure.each's 'desc' only
      # reverses within a fetched slice — the newest-first window has to be
      # translated to raw indexes here.
      def failures(offset:, limit:, class_name: nil, queue: nil)
        ensure_failure_queue!(queue)
        raw_total = @resque::Failure.count(queue)
        if class_name.nil?
          unfiltered_failures(offset, limit, raw_total, queue)
        else
          filtered_failures(offset, limit, raw_total, class_name, queue)
        end
      end

      def failure(index, queue: nil)
        ensure_failure_queue!(queue)
        normalize_failure(index, read_failure_item(index, queue))
      end

      # Hand-rolled instead of Failure.requeue/remove: those re-read by
      # index and stamp retried_at before enqueueing. Here the job is
      # enqueued from the verified record first, and the record is only
      # stamped (or removed) if it is still byte-identical.
      def requeue_failure(index, remove: false, queue: nil, allow_retried: false,
        expected_failure_id: nil, expected_failed_at: nil, expected_class: nil, expected_queue: nil)
        ensure_failure_queue!(queue)
        raw = read_raw_failure(index, queue)
        item = @resque.decode(raw)
        verify_failure_fingerprint!(index, item, failure_id: expected_failure_id,
          failed_at: expected_failed_at, class_name: expected_class, origin_queue: expected_queue)
        raise AlreadyRetriedError.new(index, item["retried_at"]) if item["retried_at"] && !allow_retried
        enqueue_failed_job!(index, item)
        retried_at = nil
        record_status = if remove
          remove_failure_record(raw, queue) ? :removed : :unchanged
        else
          retried_at = stamp_failure_record(index, raw, item, queue)
          retried_at ? :stamped : :unchanged
        end
        Models::Requeue.new(failure: normalize_failure(index, item), record_status: record_status, retried_at: retried_at)
      end

      # Normalized snapshot of all registered workers, sorted by id so
      # pagination over the unordered Redis set is deterministic.
      # `started` is an opaque string (never parsed, like failed_at).
      def workers
        expired_ids = @resque::Worker.all_workers_with_expired_heartbeats.map(&:to_s)
        @resque.workers
          .map { |worker| normalize_worker(worker, expired_ids) }
          .sort_by(&:id)
      end

      # Resque.redis_id can embed user:password@; only this stripped form
      # may reach tool responses.
      def redis_identifier
        strip_userinfo(@resque.redis_id.to_s)
      end

      private

      def read_failure_item(index, queue)
        read_failure_at(index, queue) { to_array(@resque::Failure.all(index, 1, queue)).first }
      end

      def read_raw_failure(index, queue)
        read_failure_at(index, queue) { @resque.redis.lindex(failed_list_key(queue), index) }
      end

      # Failure.count also validates the failure-queue name on the default
      # backend (anything but nil/"failed" raises ArgumentError).
      def read_failure_at(index, queue)
        count = @resque::Failure.count(queue)
        raise FailureOutOfRangeError.new(index, count) unless index >= 0 && index < count
        found = yield
        # The list can shrink between the count read and the fetch.
        raise FailureOutOfRangeError.new(index, @resque::Failure.count(queue)) if found.nil?
        found
      end

      def failed_list_key(queue)
        queue || :failed
      end

      # Only provided (non-nil) expectations are compared, failed_at
      # opaquely. failure_id (resque >= 3.2) is exact; failed_at has
      # second granularity, so a same-second neighbor can still pass it.
      def verify_failure_fingerprint!(index, item, failure_id:, failed_at:, class_name:, origin_queue:)
        matches = (failure_id.nil? || item["failure_id"] == failure_id) &&
          (failed_at.nil? || item["failed_at"] == failed_at) &&
          (class_name.nil? || item.dig("payload", "class") == class_name) &&
          (origin_queue.nil? || item["queue"] == origin_queue)
        raise StaleFailureIndexError.new(index, item) unless matches
      end

      # Also covers Resque.inline, where the job runs (and may raise) here.
      def enqueue_failed_job!(index, item)
        payload = item["payload"] || {}
        @resque::Job.create(item["queue"], payload["class"], *Array(payload["args"]))
      rescue => e
        raise RequeueFailedError.new(index, e)
      end

      # Removal by value cannot hit a neighbor, wherever the record moved.
      def remove_failure_record(raw, queue)
        @resque.redis.lrem(failed_list_key(queue), 1, raw).to_i > 0
      end

      # Redis has no compare-and-set for list items; the re-read narrows
      # the window to one round trip.
      def stamp_failure_record(index, raw, item, queue)
        key = failed_list_key(queue)
        return nil unless @resque.redis.lindex(key, index) == raw
        retried_at = Time.now.strftime("%Y/%m/%d %H:%M:%S %Z")
        @resque.redis.lset(key, index, @resque.encode(item.merge("retried_at" => retried_at)))
        retried_at
      end

      def unfiltered_failures(offset, limit, raw_total, queue)
        available = raw_total - offset
        if available <= 0
          return {records: [], total: raw_total, has_more: false, next_offset: nil}
        end
        count = [limit, available].min
        raw_start = raw_total - offset - count
        items = to_array(@resque::Failure.all(raw_start, count, queue))
        records = items.each_with_index
          .reject { |item, _i| item.nil? }
          .map { |item, i| normalize_failure(raw_start + i, item) }
          .reverse
        has_more = offset + count < raw_total
        {
          records: records,
          total: raw_total,
          has_more: has_more,
          next_offset: has_more ? offset + count : nil
        }
      end

      # Scans the list tail-backwards in chunks collecting class_name
      # matches. next_offset is a RAW cursor (raw positions consumed from
      # the newest end), not a match count — page arithmetic on it is
      # invalid, callers must pass it back verbatim.
      def filtered_failures(offset, limit, raw_total, class_name, queue)
        records = []
        cursor_after_last = nil
        has_more = false
        pos = offset
        while pos < raw_total && !has_more
          chunk_size = [FILTER_SCAN_CHUNK, raw_total - pos].min
          raw_start = raw_total - pos - chunk_size
          items = to_array(@resque::Failure.all(raw_start, chunk_size, queue))
          items.reverse_each do |item|
            index = raw_total - pos - 1
            pos += 1
            next unless item && item.dig("payload", "class") == class_name
            if records.size < limit
              records << normalize_failure(index, item)
              cursor_after_last = pos
            else
              has_more = true
              break
            end
          end
        end
        {
          records: records,
          total: @resque::Failure.count(queue, class_name),
          total_note: "scan",
          has_more: has_more,
          next_offset: has_more ? cursor_after_last : nil
        }
      end

      def normalize_worker(worker, expired_ids)
        id = worker.to_s
        job = worker.job
        Models::Worker.new(
          id: id,
          state: job.empty? ? "idle" : "working",
          queues: worker.queues,
          started: worker.started,
          processed: worker.processed,
          failed: worker.failed,
          heartbeat_expired: expired_ids.include?(id),
          current_job: job.empty? ? nil : build_job(job["payload"], queue: job["queue"], run_at: job["run_at"])
        )
      end

      # The single place mapping resque's payload keys to Models::Job.
      def build_job(payload, queue: nil, run_at: nil)
        payload ||= {}
        Models::Job.new(class_name: payload["class"], args: payload["args"], queue: queue, run_at: run_at)
      end

      def normalize_failure(index, item)
        Models::Failure.new(
          index: index,
          failed_at: item["failed_at"],
          queue: item["queue"],
          exception: item["exception"],
          error: item["error"],
          backtrace: item["backtrace"],
          worker: item["worker"],
          retried_at: item["retried_at"],
          failure_id: item["failure_id"],
          job: build_job(item["payload"])
        )
      end

      # Resque's list reads (Resque.peek, Failure.all) return a bare hash
      # (or nil) instead of a list when asked for exactly one item.
      def to_array(items)
        items.is_a?(Array) ? items : [items].compact
      end

      # On redis_multi_queue, count(nil) sums ALL failure queues while
      # all(..., nil) reads the empty default :failed list — pagination
      # over that mismatch reports has_more forever without yielding a
      # record, so a failure queue must be named explicitly.
      # On that backend `queue` is a raw Redis key, so it must name a
      # registered failure queue — never a job queue.
      def ensure_failure_queue!(queue)
        return unless multi_queue_failure_backend?
        known = @resque::Failure.queues.map(&:to_s)
        raise FailureQueueRequiredError.new(known) if queue.nil?
        raise UnknownFailureQueueError.new(queue, known) unless known.include?(queue.to_s)
      end

      def multi_queue_failure_backend?
        @resque::Failure.backend.name == "Resque::Failure::RedisMultiQueue"
      end

      def ensure_known_queue!(queue)
        known = @resque.queues
        raise UnknownQueueError.new(queue, known) unless known.include?(queue)
      end

      # Greedy to the last "@" — passwords may contain "@", "/", or spaces;
      # over-stripping is acceptable, leaking is not.
      def strip_userinfo(id)
        id.sub(%r{\A(.*?://)?.*@}, '\1')
      end
    end
  end
end
