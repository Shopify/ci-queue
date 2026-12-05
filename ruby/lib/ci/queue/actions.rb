# frozen_string_literal: true

require 'json'
require 'net/http'
require 'openssl'
require 'rbconfig'
require 'securerandom'
require 'socket'
require 'timeout'
require 'tmpdir'
require 'uri'

module CI
  module Queue
    # Shares a Redis server between the jobs of one GitHub Actions workflow run, so that the queue needs no Redis
    # server outside of it.
    #
    # One job, the host, runs Redis as a service container and opens a TCP tunnel to it, then publishes the tunnel's
    # public address in the name of a workflow artifact. Workers given an `actions://` queue URL find that artifact
    # and connect through the tunnel.
    #
    # Anyone can connect to the tunnel, so the host puts a gate in front of Redis that lets a connection through only
    # when it answers a new challenge with an OIDC token that GitHub issued to a job of the same run. Workers connect
    # through a passage, a local port that answers the challenge and then carries the Redis protocol unchanged. It
    # runs in a process of its own, as the heartbeat monitor does, so that test suites that mock time or the network
    # cannot break it.
    #
    # This file uses only the standard library, since the passage runs it as a script.
    module Actions
      Error = Class.new(StandardError)

      ISSUER = 'https://token.actions.githubusercontent.com'
      HANDSHAKE_TIMEOUT = 10
      MAX_LINE = 16 * 1024
      TUNNEL_TIMEOUT = 30
      WAIT = 600
      POLL = 5

      class << self
        # Returns a Redis queue that reaches the host's Redis server through a passage.
        def from_uri(_uri, config)
          require 'ci/queue/redis'
          Redis.new("redis://127.0.0.1:#{passage_port}", config)
        end

        # Starts the passage once per process and returns its port. The passage stops when this process exits.
        def passage_port
          @passage_port ||= begin
            @passage = IO.popen([RbConfig.ruby, __FILE__, 'connect'], 'r+')
            Integer(@passage.gets || raise(Error, 'Could not connect to the queue of this workflow run.'))
          end
        end

        def run(argv)
          case argv.first
          when 'host' then host(argv[1] || 'redis://localhost:6379')
          when 'connect' then connect
          when 'wait' then wait
          else abort 'Usage: ci-queue-actions host [REDIS_URL] | wait'
          end
        rescue Error => e
          abort "ci-queue: #{e.message}"
        end

        # Puts a gate and a tunnel in front of a Redis server, in a process that outlives this one, and writes the
        # name and path of the artifact to upload to the step's outputs. Returns the id of that process.
        def host(redis_url, env = ENV)
          raise Error, 'Hosting a queue takes a Ruby that can fork.' unless Process.respond_to?(:fork)

          redis = URI(redis_url)
          reader, writer = IO.pipe
          log = ::File.join(env['RUNNER_TEMP'] || Dir.tmpdir, 'ci-queue-actions.log')
          pid = fork do
            reader.close
            Process.setsid
            $stdin.reopen(::File::NULL)
            $stdout.reopen(log, 'a')
            $stderr.reopen($stdout)
            server = TCPServer.new('127.0.0.1', 0)
            Thread.new { gate(server, redis.host, redis.port || 6379) }
            address = tunnel(server.addr[1], env['CI_QUEUE_TUNNEL'])
            check(*address)
            writer.puts(address.join(':'))
            writer.close
            sleep
          rescue StandardError => e
            writer.puts("error: #{e.message}")
            exit!(1)
          end
          writer.close
          Process.detach(pid)
          address = reader.gets.to_s.chomp
          if address.empty? || address.start_with?('error: ')
            raise Error, "Could not host the queue, see #{log}: #{address.delete_prefix('error: ')}"
          end

          publish(address, env)
          pid
        end

        # Waits for the other jobs of this attempt of the run to finish, so that the host outlives its workers, which
        # still write their results after the last test has run. Returns whether they all finished.
        def wait(env = ENV, wait: WAIT, poll: POLL)
          api = env['GITHUB_API_URL'] || 'https://api.github.com'
          run = "#{env.fetch('GITHUB_REPOSITORY')}/actions/runs/#{env.fetch('GITHUB_RUN_ID')}"
          uri = URI("#{api}/repos/#{run}/attempts/#{env.fetch('GITHUB_RUN_ATTEMPT')}/jobs?per_page=100")
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
          loop do
            jobs = JSON.parse(get(uri, env['GITHUB_TOKEN'])).fetch('jobs')
            others = jobs.reject { |job| job['runner_name'] == env['RUNNER_NAME'] }
            return true if others.all? { |job| job['status'] == 'completed' }

            if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
              warn "ci-queue: The other jobs did not finish in #{wait} seconds."
              return false
            end

            sleep poll
          end
        rescue KeyError => e
          raise Error, "An actions:// queue only works in a GitHub Actions job: #{e.message}."
        end

        # Finds the host's address and serves a passage to it until standard input closes, after printing its port.
        def connect(env = ENV)
          address = find(env)
          enter(*address).close
          server = TCPServer.new('127.0.0.1', 0)
          $stdout.puts(server.addr[1])
          $stdout.flush
          Thread.new do
            $stdin.read
            exit
          end
          serve(server) { |client| splice(client, enter(*address)) }
        end

        # Waits for the host to publish its address in the name of an artifact of this attempt of the run.
        def find(env = ENV, wait: WAIT, poll: POLL)
          api = env['GITHUB_API_URL'] || 'https://api.github.com'
          run = "#{env.fetch('GITHUB_REPOSITORY')}/actions/runs/#{env.fetch('GITHUB_RUN_ID')}"
          uri = URI("#{api}/repos/#{run}/artifacts?per_page=100")
          pattern = /\Aci-queue-#{env.fetch('GITHUB_RUN_ATTEMPT')}-(.+)-(\d+)\z/
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
          loop do
            names = JSON.parse(get(uri, env['GITHUB_TOKEN'])).fetch('artifacts').map { |artifact| artifact['name'] }
            match = names.filter_map { |name| pattern.match(name) }.first
            return [match[1], match[2].to_i] if match
            if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
              raise Error, "No job hosted a queue for this workflow run in #{wait} seconds."
            end

            sleep poll
          end
        rescue KeyError => e
          raise Error, "An actions:// queue only works in a GitHub Actions job: #{e.message}."
        end

        # Lets connections that answer a challenge through to Redis.
        def gate(server, redis_host, redis_port)
          serve(server) do |client|
            challenge = SecureRandom.hex(16)
            client.puts(challenge)
            begin
              verify(read_line(client), challenge)
            rescue Error => e
              client.puts("refused: #{e.message}")
              next
            end
            client.puts('ok')
            splice(client, TCPSocket.new(redis_host, redis_port))
          end
        end

        # Connects to a gate and passes it, returning the connection, which then speaks the Redis protocol.
        def enter(host, port)
          remote = Socket.tcp(host, port, connect_timeout: HANDSHAKE_TIMEOUT)
          remote.puts(token(read_line(remote)))
          reply = read_line(remote)
          raise Error, "The queue refused the connection: #{reply.delete_prefix('refused: ')}" unless reply == 'ok'

          remote
        rescue StandardError
          remote&.close
          raise
        end

        # Requests an OIDC token for one challenge from GitHub.
        def token(challenge, env = ENV)
          url = env['ACTIONS_ID_TOKEN_REQUEST_URL']
          raise Error, 'The job needs the `id-token: write` permission.' unless url

          uri = URI("#{url}&audience=#{audience(challenge)}")
          JSON.parse(get(uri, env['ACTIONS_ID_TOKEN_REQUEST_TOKEN'])).fetch('value')
        end

        # Raises unless GitHub issued the token for this challenge to a job in this attempt of this run.
        def verify(token, challenge, env = ENV, keys = nil)
          header, payload, signature = token.split('.')
          raise Error, 'The answer is not a token.' unless signature

          head = JSON.parse(decode(header))
          claims = JSON.parse(decode(payload))
          jwk = (keys || jwks).find { |key| key['kid'] == head['kid'] }
          raise Error, 'The token is not signed with a key of GitHub.' unless jwk && head['alg'] == 'RS256'

          numbers = %w[n e].map { |name| OpenSSL::ASN1::Integer(OpenSSL::BN.new(decode(jwk[name]), 2)) }
          key = OpenSSL::PKey::RSA.new(OpenSSL::ASN1::Sequence(numbers).to_der)
          unless key.verify('SHA256', decode(signature), "#{header}.#{payload}")
            raise Error, 'The signature of the token is not valid.'
          end

          expected = {
            'iss' => ISSUER,
            'aud' => audience(challenge),
            'repository' => env['GITHUB_REPOSITORY'],
            'run_id' => env['GITHUB_RUN_ID'],
            'run_attempt' => env['GITHUB_RUN_ATTEMPT'],
          }
          expected.each do |claim, value|
            raise Error, "The #{claim} of the token does not match." unless value && claims[claim].to_s == value
          end
          raise Error, 'The token has expired.' unless claims['exp'].to_i > Time.now.to_i
        rescue JSON::ParserError, OpenSSL::OpenSSLError, ArgumentError => e
          raise Error, "The token is not valid: #{e.message}"
        end

        private

        def audience(challenge)
          "ci-queue-#{challenge}"
        end

        def jwks
          @jwks ||= JSON.parse(get(URI("#{ISSUER}/.well-known/jwks"))).fetch('keys')
        end

        def decode(base64url)
          base64url.to_s.tr('-_', '+/').unpack1('m')
        end

        def get(uri, bearer = nil)
          request = Net::HTTP::Get.new(uri)
          request['Authorization'] = "Bearer #{bearer}" if bearer
          options = { use_ssl: uri.scheme == 'https', open_timeout: 10, read_timeout: 10 }
          response = Net::HTTP.start(uri.host, uri.port, **options) { |http| http.request(request) }
          raise Error, "GET #{uri.host}#{uri.path} returned #{response.code}." unless response.is_a?(Net::HTTPSuccess)

          response.body
        end

        def read_line(socket)
          Timeout.timeout(HANDSHAKE_TIMEOUT) { socket.gets("\n", MAX_LINE) }.to_s.chomp
        end

        # Runs the block with each connection to the server, in a thread of its own.
        def serve(server)
          loop do
            Thread.new(server.accept) do |client|
              yield client
            rescue StandardError => e
              warn "ci-queue: #{e.message}"
            ensure
              client.close unless client.closed?
            end
          end
        end

        # Carries bytes between two sockets until both directions have closed.
        def splice(left, right)
          [[left, right], [right, left]].map do |from, to|
            Thread.new do
              IO.copy_stream(from, to)
              to.close_write
            rescue IOError, SystemCallError
              nil
            end
          end.each(&:join)
        ensure
          left.close
          right.close
        end

        # Opens a tunnel to a local port and returns its public host and port. The tunnel is a command that prints a
        # `tcp://host:port` address, with `%{port}` replaced by the local port; by default a free Pinggy tunnel over
        # ssh, with a key made for it, since Pinggy accepts any key.
        def tunnel(port, command = nil)
          command = command ? format(command, port: port) : pinggy(port)
          output = IO.popen(command, err: %i[child out])
          Timeout.timeout(TUNNEL_TIMEOUT) do
            while (line = output.gets)
              warn line
              next unless (match = %r{tcp://([^\s:/]+):(\d+)}.match(line))

              Thread.new { output.each_line { |rest| warn rest } }
              return [match[1], match[2].to_i]
            end
          end
          raise Error, 'The tunnel closed without printing an address.'
        rescue Timeout::Error
          raise Error, "The tunnel did not print an address in #{TUNNEL_TIMEOUT} seconds."
        end

        def pinggy(port)
          identity = ::File.join(Dir.mktmpdir('ci-queue-ssh-'), 'key')
          system('ssh-keygen', '-t', 'ed25519', '-N', '', '-q', '-f', identity, exception: true)
          options = %w[
            IdentitiesOnly=yes IdentityAgent=none StrictHostKeyChecking=no UserKnownHostsFile=/dev/null BatchMode=yes
            ExitOnForwardFailure=yes ServerAliveInterval=30
          ]
          ['ssh', '-F', '/dev/null', '-T', '-p', '443', '-i', identity, *options.flat_map { |option| ['-o', option] },
           '-R', "0:127.0.0.1:#{port}", 'tcp@a.pinggy.io']
        end

        # Passes the gate through the tunnel, which can take a moment to accept connections.
        def check(host, port, attempts: 5)
          enter(host, port).close
        rescue StandardError
          raise if (attempts -= 1).zero?

          sleep 2
          retry
        end

        def publish(address, env)
          host, _, port = address.rpartition(':')
          path = ::File.join(env['RUNNER_TEMP'] || Dir.tmpdir, 'ci-queue-endpoint.txt')
          ::File.write(path, "#{address}\n")
          name = "ci-queue-#{env.fetch('GITHUB_RUN_ATTEMPT')}-#{host}-#{port}"
          ::File.write(env['GITHUB_OUTPUT'], "name=#{name}\npath=#{path}\n", mode: 'a') if env['GITHUB_OUTPUT']
          puts "Hosting the queue at #{address}."
        end
      end
    end
  end
end

CI::Queue::Actions.run(ARGV) if $PROGRAM_NAME == __FILE__
