# frozen_string_literal: true
module CI
  module Queue
    module Redis
      class Base
        include Common

        TEN_MINUTES = 60 * 10
        CONNECTION_ERRORS = [
          ::Redis::BaseConnectionError,
          ::SocketError, # https://github.com/redis/redis-rb/pull/631
        ].freeze

        DEFAULT_TIMEOUT = 2

        module RedisInstrumentation
          def call(command, redis_config)
            logger = redis_config.custom[:debug_log]
            logger.info("Running '#{command}'")
            result = super
            logger.info("Finished '#{command}': #{result}")
            result
          end

          def call_pipelined(commands, redis_config)
            logger = redis_config.custom[:debug_log]
            logger.info("Running '#{commands}'")
            result = super
            logger.info("Finished '#{commands}': #{result}")
            result
          end
        end

        def initialize(redis_url, config)
          @redis_url = redis_url
          @config = config
          if ::Redis::VERSION > "5.0.0"
            @redis = ::Redis.new(
              url: redis_url,
              # Booting a CI worker is costly, so in case of a Redis blip,
              # it makes sense to retry for a while before giving up.
              reconnect_attempts: reconnect_attempts,
              middlewares: custom_middlewares,
              ssl_params: self.class.redis_ssl_params(ssl_verify: redis_ssl_verify?),
              custom: custom_config,
              timeout: DEFAULT_TIMEOUT,
            )
          else
            @redis = ::Redis.new(
              url: redis_url,
              timeout: DEFAULT_TIMEOUT,
              ssl_params: self.class.redis_ssl_params(ssl_verify: redis_ssl_verify?),
            )
          end
        end

        # TLS (`rediss://`) connections verify the server certificate and hostname
        # by default. Some hosted Redis providers present self-signed certificates;
        # those deployments can either trust the issuing CA (e.g. via `SSL_CERT_FILE`)
        # or explicitly opt out of verification with `CI_QUEUE_REDIS_SSL_VERIFY=0`.
        def self.redis_ssl_params(ssl_verify:)
          ssl_verify ? {} : { verify_mode: OpenSSL::SSL::VERIFY_NONE }
        end

        def redis_ssl_verify?
          return true unless @config.respond_to?(:redis_ssl_verify)

          @config.redis_ssl_verify != false
        end

        def reconnect_attempts
          return [] if ENV["CI_QUEUE_DISABLE_RECONNECT_ATTEMPTS"]

          [0, 0, 0.1, 0.5, 1, 3, 5]
        end

        def with_heartbeat(id, lease: nil)
          if heartbeat_enabled?
            ensure_heartbeat_thread_alive!
            heartbeat_state.set(:tick, id, lease, Process.clock_gettime(Process::CLOCK_MONOTONIC))
          end

          yield
        ensure
          heartbeat_state.set(:reset) if heartbeat_enabled?
        end

        def ensure_heartbeat_thread_alive!
          return unless heartbeat_enabled?
          return if @heartbeat_thread&.alive?

          @heartbeat_thread = Thread.start { heartbeat }
        end

        def boot_heartbeat_process!
          return unless heartbeat_enabled?

          heartbeat_process.boot!
        end

        def stop_heartbeat!
          return unless heartbeat_enabled?

          heartbeat_state.set(:stop)
          heartbeat_process.shutdown!
        end

        def custom_config
          return unless config.debug_log

          require 'logger'
          { debug_log: Logger.new(config.debug_log) }
        end

        def custom_middlewares
          return unless config.debug_log

          [RedisInstrumentation]
        end

        def exhausted?
          queue_initialized? && size == 0
        end

        def expired?
          if (created_at = redis.get(key('created-at')))
            (created_at.to_f + config.redis_ttl + TEN_MINUTES) < CI::Queue.time_now.to_f
          else
            # if there is no created at set anymore we assume queue is expired
            true
          end
        end

        def created_at=(timestamp)
          redis.setnx(key('created-at'), timestamp)
        end

        def size
          redis.multi do |transaction|
            transaction.llen(key('queue'))
            transaction.zcard(key('running'))
          end.inject(:+)
        end

        def remaining
          redis.llen(key('queue'))
        end

        def running
          redis.zcard(key('running'))
        end

        def test_ids
          redis.multi do |transaction|
            transaction.lrange(key('queue'), 0, -1)
            transaction.zrange(key('running'), 0, -1)
          end.flatten
        end

        def to_a
          test_ids.reverse.map do |entry|
            index.fetch(entry) do
              test_id = CI::Queue::QueueEntry.test_id(entry)
              index.fetch(test_id)
            end
          end
        end

        def progress
          progress = total - size
          progress < 0 ? 0 : progress
        end

        def wait_for_master(timeout: 30, allow_streaming: false)
          return true if master?
          return true if queue_initialized?
          return true if allow_streaming && streaming?

          (timeout * 10 + 1).to_i.times do
            if queue_initialized? || (allow_streaming && streaming?)
              return true
            else
              sleep 0.1
            end
          end

          raise LostMaster, "The master worker is still `#{master_status}` after #{timeout} seconds waiting."
        end

        def workers_count
          redis.scard(key('workers'))
        end

        def queue_initialized?
          @queue_initialized ||= begin
            status = master_status
            status == 'ready' || status == 'finished'
          end
        end

        def streaming?
          master_status == 'streaming'
        end

        def queue_initializing?
          master_status == 'setup'
        end

        def increment_test_failed(pipeline: redis)
          pipeline.incr(key('test_failed_count'))
        end

        def test_failed
          redis.get(key('test_failed_count')).to_i
        end

        def max_test_failed?
          return false if config.max_test_failed.nil?

          test_failed >= config.max_test_failed
        end

        private

        attr_reader :redis, :redis_url

        def with_redis_timeout(timeout)
          prev = redis._client.timeout
          redis._client.timeout = timeout
          yield
        ensure
          redis._client.timeout = prev
        end

        def measure
          starting = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          yield
          Process.clock_gettime(Process::CLOCK_MONOTONIC) - starting
        end

        def key(*args)
          ['build', build_id, *args].join(':')
        end

        def build_id
          config.build_id
        end

        def master_status
          redis.get(key('master-status'))
        end

        def eval_script(script, keys:, argv:, pipeline: redis)
          # A NOSCRIPT inside a MULTI or a pipeline is only known after the other commands ran, so it cannot be
          # retried there. EVAL sends the source and never answers NOSCRIPT.
          return pipeline.eval(script_source(script), keys: keys, argv: argv) unless pipeline.equal?(redis)

          with_script_reload(script) do |sha|
            redis.evalsha(sha, keys: keys, argv: argv)
          end
        end

        def load_script(script)
          @scripts_cache ||= {}
          @scripts_cache[script] ||= redis.script(:load, script_source(script))
        end

        # Redis keeps loaded scripts in memory and does not replicate SCRIPT LOAD (Redis 7), so a restart or a
        # failover to a replica forgets them, and EVALSHA then answers NOSCRIPT. Load the script again and retry once.
        def with_script_reload(script)
          yield load_script(script)
        rescue ::Redis::CommandError => error
          raise unless error.message.start_with?('NOSCRIPT')

          @scripts_cache.delete(script)
          yield load_script(script)
        end

        def script_source(script)
          @scripts_source ||= {}
          @scripts_source[script] ||= read_script(script)
        end

        def read_script(name)
          resolve_lua_includes(
            ::File.read(::File.join(CI::Queue::DEV_SCRIPTS_ROOT, "#{name}.lua")),
            CI::Queue::DEV_SCRIPTS_ROOT,
          )
        rescue SystemCallError
          resolve_lua_includes(
            ::File.read(::File.join(CI::Queue::RELEASE_SCRIPTS_ROOT, "#{name}.lua")),
            CI::Queue::RELEASE_SCRIPTS_ROOT,
          )
        end

        def resolve_lua_includes(script, root)
          script.gsub(/^-- @include (\S+)$/) do
            ::File.read(::File.join(root, "#{$1}.lua"))
          end
        end

        class HeartbeatProcess
          MAX_RESTART_ATTEMPTS = 3

          # Cached command marker. Passing this frozen String instead of the
          # :tick! Symbol avoids allocating a 'tick!' String (from Symbol#to_s)
          # on every heartbeat, which fires once per running test per worker.
          TICK_COMMAND = 'tick!'.freeze

          def initialize(redis_url, zset_key, owners_key, leases_key, ssl_verify: true)
            @redis_url = redis_url
            @ssl_verify = ssl_verify
            @zset_key = zset_key
            @owners_key = owners_key
            @leases_key = leases_key
          end

          def boot!
            child_read, @pipe = IO.pipe
            ready_pipe, child_write = IO.pipe
            @pipe.binmode
            @pid = Process.spawn(
              { 'CI_QUEUE_REDIS_SSL_VERIFY' => @ssl_verify ? '1' : '0' },
              RbConfig.ruby,
              ::File.join(__dir__, "monitor.rb"),
              @redis_url,
              @zset_key,
              @owners_key,
              @leases_key,
              in: child_read,
              out: child_write,
            )
            child_read.close
            child_write.close

            # Check the process is alive.
            if ready_pipe.wait_readable(10)
              ready_pipe.gets
              ready_pipe.close
              Process.kill(0, @pid)
            else
              Process.kill(0, @pid)
              Process.wait(@pid)
              raise "Monitor child wasn't ready after 10 seconds"
            end
            @pipe
          end

          def shutdown!
            @pipe.close
            begin
              _, status = Process.waitpid2(@pid)
              status
            rescue Errno::ECHILD
              nil
            end
          end

          def tick!(id, lease)
            send_message(TICK_COMMAND, id: id, lease: lease.to_s)
            @restart_attempts = 0
          rescue IOError, Errno::EPIPE => error
            @restart_attempts = (@restart_attempts || 0) + 1
            raise if @restart_attempts > MAX_RESTART_ATTEMPTS

            restart!
            retry
          end

          private

          def restart!
            @pipe.close rescue nil
            begin
              Process.kill(:TERM, @pid)
              Process.waitpid2(@pid)
            rescue Errno::ESRCH, Errno::ECHILD
              nil
            end
            boot!
          end

          def send_message(*message)
            payload = message.to_json
            @pipe.write([payload.bytesize].pack("L").b, payload)
          end
        end

        class State
          def initialize
            @state = nil
            @mutex = Mutex.new
            @cond = ConditionVariable.new
          end

          def set(*state)
            @state = state
            @mutex.synchronize do
              @cond.broadcast
            end
          end

          def wait(timeout)
            @mutex.synchronize do
              @cond.wait(@mutex, timeout)
            end
            @state
          end
        end

        def heartbeat_state
          @heartbeat_state ||= State.new
        end

        def heartbeat_process
          @heartbeat_process ||= HeartbeatProcess.new(
            @redis_url,
            key('running'),
            key('owners'),
            key('leases'),
            ssl_verify: redis_ssl_verify?,
          )
        end

        def heartbeat_enabled?
          config.max_missed_heartbeat_seconds
        end

        def heartbeat
          Thread.current.name = "CI::Queue#heartbeat"
          Thread.current.abort_on_exception = true

          capped = false

          loop do
            command = heartbeat_state.wait(1) # waits for max 1 second but wakes up immediately if we receive a command

            case command&.first
            when :tick
              next if capped

              max_duration = config.heartbeat_max_test_duration
              if max_duration
                # command = [:tick, entry_id, lease_id, started_at]
                # Use the absolute start time from when with_heartbeat was called so that
                # the elapsed calculation is not skewed by heartbeat thread startup delay.
                elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - command[3]
                if elapsed >= max_duration
                  capped = true
                  next
                end
              end

              # command = [:tick, entry_id, lease_id, started_at]
              heartbeat_process.tick!(command[1], command[2])
            when :reset
              # Test finished, stop ticking until next test starts
              capped = false
            when :stop
              break
            end
          end
        end
      end
    end
  end
end
