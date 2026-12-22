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

      class UnsupportedFailureBackendError < StandardError
        def initialize(backend)
          super("Changing failures needs the Redis or redis_multi_queue failure backend " \
            "(directly or first in Failure::Multiple); the active backend is #{backend.inspect}.")
        end
      end

      class FailureNotFoundError < StandardError
        def initialize(failure_id, list)
          super("No failure with failure_id #{failure_id.inspect} in the #{list} list — it may " \
            "have been removed; re-list. Failures recorded before Resque 3.1 or with " \
            "Resque::Failure.generate_failure_ids disabled have no failure_id and cannot be changed here.")
        end
      end

      class AlreadyRetriedError < StandardError
        def initialize(failure_id, retried_at)
          super("Failure #{failure_id} was already retried at #{retried_at}; a job that " \
            "fails again gets a new failure record. Re-enqueueing it again risks a duplicate " \
            "job run — pass allow_retried: true only if that is intended.")
        end
      end

      class ConcurrentChangeError < StandardError
        def initialize(failure_id)
          super("Failure #{failure_id} kept changing concurrently; nothing was changed — " \
            "re-list before acting again.")
        end
      end

      class RequeueFailedError < StandardError
        def initialize(failure_id, error, restored:)
          outcome = if restored
            "The failure record was left unchanged."
          else
            "The failure record was changed or deleted concurrently, so it could not be " \
              "restored; the job was not enqueued. Re-list: if the record still carries this " \
              "attempt's retried_at stamp, pass allow_retried: true to try again."
          end
          super("Re-enqueueing failure #{failure_id} raised #{error.class}: " \
            "#{error.message.chomp(".")}. #{outcome}")
        end
      end

      class FailureInterruptedError < StandardError
        OUTCOMES = {
          unchanged: "Nothing was changed.",
          maybe_stamped: "The job was not enqueued, but the record may already carry a retried_at " \
            "stamp — re-list, and if it does, pass allow_retried: true to try again.",
          maybe_removed: "The record may or may not have been deleted — re-list to check."
        }.freeze

        def initialize(failure_id, error, action:, outcome:)
          super("Redis raised #{error.class} (#{error.message.chomp(".")}) while #{action} " \
            "failure #{failure_id}. #{OUTCOMES.fetch(outcome)}")
        end
      end

      RETRIED_AT_FORMAT = "%Y/%m/%d %H:%M:%S UTC"
      REDIS_FAILURE_BACKEND = "Resque::Failure::Redis"
      MULTI_QUEUE_FAILURE_BACKEND = "Resque::Failure::RedisMultiQueue"

      Claim = Data.define(:raw, :stamped, :item, :index, :retried_at)
      private_constant :Claim

      # Chunk size for the tail-backwards scan under a class_name filter.
      FILTER_SCAN_CHUNK = 100
      MAX_LIST_INDEX = 2**63 - 1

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
      # list positions (the lookup hint requeue/remove take). Failures are RPUSH'd so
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

      # Not Failure.requeue/remove: they address by index. Claiming the
      # record before enqueueing keeps concurrent retries from both enqueueing.
      def requeue_failure(failure_id, index: nil, remove: false, queue: nil, allow_retried: false)
        ensure_failure_id!(failure_id)
        redis_step(failure_id, "retrying", :unchanged) { ensure_mutable_failure_list!(queue) }
        key = failed_list_key(queue)
        claim = claim_failure(key, failure_id, index, allow_retried)
        enqueue_claimed_job!(key, failure_id, claim)
        record_status = remove ? remove_claimed_record(key, claim) : :stamped
        Models::Requeue.new(
          failure: normalize_failure(claim.index, claim.item),
          record_status: record_status,
          retried_at: claim.retried_at
        )
      end

      # LREM by value is atomic on its own, so unlike a retry no claim is
      # needed: it can neither hit a shifted neighbor nor undo a concurrent
      # resque-web delete.
      def remove_failure(failure_id, index: nil, queue: nil)
        ensure_failure_id!(failure_id)
        redis_step(failure_id, "clearing", :unchanged) { ensure_mutable_failure_list!(queue) }
        key = failed_list_key(queue)
        2.times do
          raw, item, found_at = redis_step(failure_id, "clearing", :unchanged) { find_failure(key, failure_id, index) }
          removed, removed_at = redis_step(failure_id, "clearing", :maybe_removed) { remove_newest_copy(key, raw, found_at) }
          if removed
            return Models::Removal.new(failure: normalize_failure(removed_at, item), remaining_failures: list_length(key))
          end
        end
        raise ConcurrentChangeError.new(failure_id)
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
        count = @resque::Failure.count(queue)
        raise FailureOutOfRangeError.new(index, count) unless index >= 0 && index < count
        item = to_array(@resque::Failure.all(index, 1, queue)).first
        # The list can shrink between the count read and the fetch.
        raise FailureOutOfRangeError.new(index, @resque::Failure.count(queue)) if item.nil?
        item
      end

      def failed_list_key(queue)
        queue || :failed
      end

      def ensure_failure_id!(failure_id)
        return if failure_id.is_a?(String) && !failure_id.empty?
        raise ArgumentError, "failure_id must be a non-empty string"
      end

      # Read after a completed write: a Redis error here must not turn a
      # done removal into an error response.
      def list_length(key)
        @resque.redis.llen(key)
      rescue Redis::BaseError
        nil
      end

      # A miss means a concurrent retry or removal got there first; one
      # re-resolve turns that into the matching precise error.
      def claim_failure(key, failure_id, hint, allow_retried)
        2.times do
          raw, item, index = redis_step(failure_id, "retrying", :unchanged) { find_failure(key, failure_id, hint) }
          if !item["retried_at"].to_s.empty? && !allow_retried
            raise AlreadyRetriedError.new(failure_id, item["retried_at"])
          end
          retried_at = Time.now.utc.strftime(RETRIED_AT_FORMAT)
          stamped = @resque.encode(item.merge("retried_at" => retried_at))
          claimed = redis_step(failure_id, "retrying", :maybe_stamped) { replace_failure_record(key, raw, stamped) }
          return Claim.new(raw: raw, stamped: stamped, item: item, index: index, retried_at: retried_at) if claimed
          hint = nil
        end
        raise ConcurrentChangeError.new(failure_id)
      end

      def find_failure(key, failure_id, hint)
        needle = @resque.encode(failure_id)
        failure_at_hint(key, failure_id, needle, hint) ||
          scan_newest_first(key, failure_id, needle) ||
          raise(FailureNotFoundError.new(failure_id, key))
      end

      def failure_at_hint(key, failure_id, needle, hint)
        return nil unless hint.is_a?(Integer) && hint.between?(0, MAX_LIST_INDEX)
        raw = @resque.redis.lindex(key, hint)
        item = failure_with_id(raw, failure_id, needle)
        [raw, item, hint] if item
      end

      def scan_newest_first(key, failure_id, needle)
        pos = @resque.redis.llen(key)
        while pos > 0
          start = [pos - FILTER_SCAN_CHUNK, 0].max
          @resque.redis.lrange(key, start, pos - 1).each_with_index.reverse_each do |raw, i|
            item = failure_with_id(raw, failure_id, needle)
            return [raw, item, start + i] if item
          end
          pos = start
        end
        nil
      end

      # Skips resque's "" deletion sentinel and corrupt records instead of
      # crashing on them; the substring test avoids decoding every record.
      def failure_with_id(raw, failure_id, needle)
        return nil unless raw.is_a?(String) && raw.include?(needle)
        item = begin
          @resque.decode(raw)
        rescue
          nil
        end
        item if item.is_a?(Hash) && item["failure_id"] == failure_id
      end

      # Byte-identical copies can only be told apart by position. LREM -1
      # deletes the newest; if a copy still sits at found_at, a newer twin
      # went instead and its index is unknown.
      def remove_newest_copy(key, raw, found_at)
        removed, at_found = @resque.redis.multi do |transaction|
          transaction.lrem(key, -1, raw)
          transaction.lindex(key, found_at)
        end
        [removed.to_i > 0, (at_found == raw) ? nil : found_at]
      end

      # LINSERT and LREM both act on the first copy of `from`, so in one
      # MULTI this swaps exactly that copy, wherever it has moved.
      def replace_failure_record(key, from, to)
        _inserted, removed = @resque.redis.multi do |transaction|
          transaction.linsert(key, :before, from, to)
          transaction.lrem(key, 1, from)
        end
        removed.to_i > 0
      end

      # Also covers Resque.inline, where the job runs (and may raise) here.
      def enqueue_claimed_job!(key, failure_id, claim)
        payload = claim.item["payload"] || {}
        @resque::Job.create(claim.item["queue"], payload["class"], *Array(payload["args"]))
      rescue => e
        restored = begin
          replace_failure_record(key, claim.stamped, claim.raw)
        rescue Redis::BaseError
          false
        end
        raise RequeueFailedError.new(failure_id, e, restored: restored)
      end

      # The job is enqueued by now: nothing may raise, or a resend would
      # enqueue it again. A record left behind keeps its retried_at stamp.
      def remove_claimed_record(key, claim)
        (@resque.redis.lrem(key, 1, claim.stamped).to_i > 0) ? :removed : :not_removed
      rescue Redis::BaseError
        :remove_failed
      end

      def redis_step(failure_id, action, outcome)
        yield
      rescue Redis::BaseError => e
        raise FailureInterruptedError.new(failure_id, e, action: action, outcome: outcome)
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
            next unless item.is_a?(Hash) && item["payload"].is_a?(Hash) && item["payload"]["class"] == class_name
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
        payload = {} unless payload.is_a?(Hash)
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

      # Mutations bypass the backend facade and touch the Redis list
      # directly, so only backends that store failures there qualify.
      def ensure_mutable_failure_list!(queue)
        unless failure_backend_is?(REDIS_FAILURE_BACKEND) || failure_backend_is?(MULTI_QUEUE_FAILURE_BACKEND)
          raise UnsupportedFailureBackendError.new(@resque::Failure.backend)
        end
        ensure_failure_queue!(queue)
        return if multi_queue_failure_backend? || queue.nil? || queue.to_s == "failed"
        raise ArgumentError, "invalid failure queue #{queue.inspect}: the Redis failure backend " \
          "has a single failed list — omit queue"
      end

      def multi_queue_failure_backend?
        failure_backend_is?(MULTI_QUEUE_FAILURE_BACKEND)
      end

      # Failure::Multiple (and resque-retry's subclass) delegates count,
      # all and queues to its first backend — that one decides the layout.
      # Compared by name: RedisMultiQueue may never have been loaded.
      def failure_backend_is?(name)
        backend = @resque::Failure.backend
        backend = backend.classes.first while backend.respond_to?(:classes)
        backend.respond_to?(:ancestors) && backend.ancestors.any? { |mod| mod.name == name }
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
