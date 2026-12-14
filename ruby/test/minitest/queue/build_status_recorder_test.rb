# frozen_string_literal: true
require 'test_helper'
require 'concurrent/set'

module Minitest::Queue
  class BuildStatusRecorderTest < Minitest::Test
    include ReporterTestHelper

    def setup
      @redis_url = ENV.fetch('REDIS_URL', 'redis://localhost:6379/0')
      @redis = ::Redis.new(url: @redis_url)
      @redis.flushdb
      @queue = worker(1)
      @reporter = BuildStatusRecorder.new(build: @queue.build)
      @reporter.start
    end

    def test_aggregation
      reserve(@queue, "a")
      @reporter.record(result('a', failure: "Something went wrong"))
      reserve(@queue, "b")
      @reporter.record(result('b', unexpected_error: true))
      reserve(@queue, "h")
      @reporter.record(result('h', failure: "Something went wrong", requeued: true))

      second_queue = worker(2)
      second_reporter = BuildStatusRecorder.new(build: second_queue.build)
      second_reporter.start

      reserve(second_queue, "c")
      second_reporter.record(result('c', failure: "Something went wrong"))
      reserve(second_queue, "d")
      second_reporter.record(result('d', unexpected_error: true))
      reserve(second_queue, "e")
      second_reporter.record(result('e', skipped: true))
      reserve(second_queue, "f")
      second_reporter.record(result('f', unexpected_error: true))
      reserve(second_queue, "g")
      second_reporter.record(result('g', requeued: true))
      reserve(second_queue, "h")
      second_reporter.record(result('h', skipped: true, requeued: true))
      retry_queue = CI::Queue::Redis::Retry.new([Minitest::Queue.fake_entry("b").queue_entry], second_queue.config, redis: @redis)
      retry_reporter = BuildStatusRecorder.new(build: retry_queue.build)
      retry_reporter.start
      retry_queue.poll { retry_reporter.record(result('b')) }

      # 9 runs × 1 assertion each (helper sets runnable.assertions += 1); real assertion count from delta_for
      assert_equal 9, summary.assertions
      # W1: a, h (2 failures). W2: c. h's error report is not replaced (W2 recorded requeue), so no correction for h.
      assert_equal 3, summary.failures
      assert_equal 2, summary.errors
      assert_equal 1, summary.skips
      assert_equal 2, summary.requeues
      # a, c, d, f, and h (W2 recorded h as requeue, so h's error report was not replaced/deleted)
      assert_equal 5, summary.error_reports.size
      # W2's success on "b" replaced W1's error, so record_flaky("b") was called
      assert_equal 1, summary.flaky_reports.size
    end

    def test_rejected_worker_success_keeps_recorded_failure
      reserve(@queue, "a")
      @reporter.record(result("a", failure: "Something went wrong"))
      second_queue = worker(2)
      second_reporter = BuildStatusRecorder.new(build: second_queue.build)
      second_reporter.start
      reserve(second_queue, "a")
      second_reporter.record(result("a"))

      assert_equal 1, summary.error_reports.size
      assert_equal 1, summary.failures
      assert_empty summary.flaky_reports
      refute_predicate @queue.retry_queue, :exhausted?
    end

    def test_retry_keeps_failure_until_the_selected_test_passes
      entry = Minitest::Queue.fake_entry("a").queue_entry
      reserve(@queue, "a")
      @reporter.record(result("a", failure: "Something went wrong"))

      retry_queue = @queue.retry_queue
      refute retry_queue.build.record_success(entry)
      retry_queue.poll { refute retry_queue.build.record_success(entry, skip_flaky_record: true) }
      assert_equal 1, summary.error_reports.size

      retry_queue = @queue.retry_queue
      retry_queue.poll { refute retry_queue.build.record_error(entry, "Still failing") }
      assert_equal 1, summary.error_reports.size

      retry_queue = @queue.retry_queue
      retry_queue.poll { assert retry_queue.build.record_success(entry) }
      @summary = nil
      assert_empty summary.error_reports
      assert_equal 0, summary.failures
      assert_equal 1, summary.flaky_reports.size
    end

    def test_retry_clears_only_the_matching_failure_and_accounting
      selected = Minitest::Queue.fake_entry("a")
      unrelated = Minitest::Queue.fake_entry("b")
      reserve(@queue, "a")
      @reporter.record(result("a", failure: "Selected failure"))
      reserve(@queue, "b")
      @reporter.record(result("b", failure: "Unrelated failure"))

      retry_queue = CI::Queue::Redis::Retry.new([selected.queue_entry], @queue.config, redis: @redis)
      retry_queue.poll do
        refute retry_queue.build.record_success(unrelated.queue_entry)
        assert retry_queue.build.record_success(selected.queue_entry)
        refute retry_queue.build.record_success(selected.queue_entry)
      end

      assert_equal [unrelated.id], @queue.build.failed_tests
      assert_equal 1, summary.failures
      assert_equal [selected.id], summary.flaky_reports
    end

    def test_retrying_test_reverse
      yielded = false

      test = nil

      @queue.poll do |_test|
        test = _test
        assert_equal "a", test.method_name
        @reporter.record(result(test.method_name))

        assert_equal 0, summary.error_reports.size

        yielded = true
        break
      end

      assert yielded, "@queue.poll didn't yield"

      second_queue = worker(2)
      second_reporter = BuildStatusRecorder.new(build: second_queue.build)
      second_reporter.start

      # pretend we reserved the same test again
      reserve(second_queue, "a")
      second_reporter.record(result("a", failure: "Something went wrong"))
      assert_equal 0, summary.error_reports.size
      assert_equal 0, @queue.test_failed
      # Second worker's record_error returned false (duplicate ack), so local counters were not incremented
      assert_equal 0, second_reporter.failures
    end

    def test_static_queue_record_success
      static_queue = CI::Queue::Static.new(['test_example'], CI::Queue::Configuration.new(build_id: '42', worker_id: '1'))
      static_reporter = BuildStatusRecorder.new(build: static_queue.build)
      static_reporter.start

      static_reporter.record(result('test_example'))

      assert_equal 1, static_reporter.assertions
      assert_equal 0, static_reporter.failures
      assert_equal 0, static_reporter.errors
      assert_equal 0, static_reporter.skips
      assert_equal 0, static_reporter.requeues
    end

    def test_duplicate_success_does_not_increment_skips
      # Worker 1 records success for "a" first
      reserve(@queue, "a")
      @reporter.record(result("a", skipped: true))
      assert_equal 1, @reporter.skips

      # Worker 2 records success for same test "a" (duplicate ack)
      second_queue = worker(2)
      second_reporter = BuildStatusRecorder.new(build: second_queue.build)
      second_reporter.start
      reserve(second_queue, "a")
      second_reporter.record(result("a", skipped: true))

      # Second reporter did not increment skips because record_success returned false
      assert_equal 0, second_reporter.skips
    end

    def test_build_record_methods_return_boolean
      # Redis build: first to ack returns true, duplicate returns false
      reserve(@queue, "a")
      entry_a = Minitest::Queue.fake_entry("a").queue_entry
      assert_equal true, @queue.build.record_success(entry_a)
      entry_b = Minitest::Queue.fake_entry("b").queue_entry
      assert_equal true, @queue.build.record_requeue(entry_b)

      second_queue = worker(2)
      reserve(second_queue, "a")
      assert_equal false, second_queue.build.record_success(entry_a)
    end

    def test_static_build_record_returns_true
      static_queue = CI::Queue::Static.new(['test_example'], CI::Queue::Configuration.new(build_id: '42', worker_id: '1'))
      build = static_queue.build

      entry = CI::Queue::QueueEntry.format("test_example", __FILE__)
      assert_equal true, build.record_success(entry)
      assert_equal true, build.record_requeue(entry)
      assert_equal true, build.record_error(entry, "payload")
    end

    private

    def reserve(queue, method_name)
      entry = Minitest::Queue.fake_entry(method_name)
      lease = @redis.incr('build:42:lease-counter').to_s
      @redis.hset('build:42:leases', entry.queue_entry, lease)
      queue.send(:reserve_entry, entry.queue_entry, lease)
    end

    def worker(id)
      result = nil
      capture_io do
        result = CI::Queue::Redis.new(
          @redis_url,
          CI::Queue::Configuration.new(
            build_id: '42',
            worker_id: id.to_s,
            timeout: 0.2,
          ),
        ).populate([Minitest::Queue.fake_entry("a")])
      end
      result
    end

    def summary
      @summary ||= Minitest::Queue::BuildStatusReporter.new(supervisor: @queue.supervisor)
    end
  end
end
