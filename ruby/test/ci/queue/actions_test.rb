# frozen_string_literal: true
require 'test_helper'
require 'ci/queue/actions'

class CI::Queue::ActionsTest < Minitest::Test
  Actions = CI::Queue::Actions

  ENVIRONMENT = {
    'GITHUB_REPOSITORY' => 'acme/widgets',
    'GITHUB_RUN_ID' => '42',
    'GITHUB_RUN_ATTEMPT' => '2',
  }.freeze

  def setup
    @key = OpenSSL::PKey::RSA.new(2048)
    @keys = [{ 'kid' => 'key-1', 'n' => encode(@key.n.to_s(2)), 'e' => encode(@key.e.to_s(2)) }]
    @threads = []
    @servers = []
    @redis_url = ENV.fetch('REDIS_URL', 'redis://localhost:6379/0')
  end

  def teardown
    @threads.each(&:kill)
    @servers.each(&:close)
    Process.kill('KILL', -@host) if @host
    @env&.each_key { |key| ENV.delete(key) }
    Actions.instance_variable_get(:@passage)&.close
    %i[@passage @passage_port].each { |name| Actions.instance_variable_set(name, nil) }
  end

  def test_verify_accepts_a_token_of_the_same_run
    assert_nil Actions.verify(token, 'abc', ENVIRONMENT, @keys)
  end

  def test_verify_refuses_other_tokens
    {
      'ci-queue-other' => token('aud' => 'ci-queue-other'),
      'repository' => token('repository' => 'acme/fork'),
      'run_id' => token('run_id' => '43'),
      'run_attempt' => token('run_attempt' => '1'),
      'iss' => token('iss' => 'https://example.com'),
      'expired' => token('exp' => Time.now.to_i - 1),
      'signature' => token.sub(/[^.]+\z/, encode('forged')),
      'key of GitHub' => token({}, 'kid' => 'key-2'),
      'not a token' => 'hello',
    }.each do |reason, answer|
      error = assert_raises(Actions::Error, reason) { Actions.verify(answer, 'abc', ENVIRONMENT, @keys) }
      assert_match(/aud|#{reason}/, error.message)
    end
  end

  def test_verify_refuses_every_token_outside_of_a_run
    assert_raises(Actions::Error) { Actions.verify(token, 'abc', {}, @keys) }
  end

  def test_token_names_the_missing_permission
    error = assert_raises(Actions::Error) { Actions.token('abc', {}) }
    assert_match(/id-token: write/, error.message)
  end

  def test_gate_lets_an_answered_challenge_through
    Actions.stubs(:token).returns('a-token')
    Actions.stubs(:verify).with('a-token', anything)
    remote = Actions.enter('127.0.0.1', gate_port(echo_port))
    remote.puts('PING')
    assert_equal "PING\n", remote.gets
  ensure
    remote&.close
  end

  def test_gate_refuses_a_wrong_answer
    Actions.stubs(:token).returns('a-token')
    Actions.stubs(:verify).raises(Actions::Error, 'The run_id of the token does not match.')
    error = assert_raises(Actions::Error) { Actions.enter('127.0.0.1', gate_port(echo_port)) }
    assert_equal 'The queue refused the connection: The run_id of the token does not match.', error.message
  end

  def test_find_reads_the_address_from_the_artifact_of_this_attempt
    names = %w[coverage ci-queue-1-old.example.com-1 ci-queue-2-a.b-c.example.com-41234]
    Actions.stubs(:get).returns(JSON.dump('artifacts' => names.map { |name| { 'name' => name } }))
    assert_equal ['a.b-c.example.com', 41_234], Actions.find(ENVIRONMENT.merge('GITHUB_TOKEN' => 'secret'))
  end

  def test_find_waits_for_the_artifact
    Actions.stubs(:get).returns(JSON.dump('artifacts' => []))
    error = assert_raises(Actions::Error) { Actions.find(ENVIRONMENT, wait: 0.1, poll: 0.05) }
    assert_match(/No job hosted a queue/, error.message)
  end

  def test_find_fails_outside_of_actions
    error = assert_raises(Actions::Error) { Actions.find({}) }
    assert_match(/only works in a GitHub Actions job/, error.message)
  end

  def test_wait_returns_when_the_other_jobs_have_finished
    jobs = [
      { 'runner_name' => 'runner-1', 'status' => 'in_progress' },
      { 'runner_name' => 'runner-2', 'status' => 'completed' },
      { 'runner_name' => nil, 'status' => 'completed' },
    ]
    Actions.stubs(:get).returns(JSON.dump('jobs' => jobs))
    assert Actions.wait(ENVIRONMENT.merge('RUNNER_NAME' => 'runner-1'))
  end

  def test_wait_gives_up_on_jobs_that_do_not_finish
    jobs = [{ 'runner_name' => 'runner-1', 'status' => 'in_progress' }, { 'runner_name' => nil, 'status' => 'queued' }]
    Actions.stubs(:get).returns(JSON.dump('jobs' => jobs))
    _, err = capture_io do
      refute Actions.wait(ENVIRONMENT.merge('RUNNER_NAME' => 'runner-1'), wait: 0.1, poll: 0.05)
    end
    assert_match(/did not finish in 0\.1 seconds/, err)
  end

  def test_wait_fails_outside_of_actions
    error = assert_raises(Actions::Error) { Actions.wait({}) }
    assert_match(/only works in a GitHub Actions job/, error.message)
  end

  def test_host_publishes_a_tunnel_to_a_gate
    skip 'fork is not available' unless Process.respond_to?(:fork)

    Actions.stubs(:token).returns('a-token')
    Actions.stubs(:verify)
    Dir.mktmpdir do |dir|
      output = File.join(dir, 'output')
      env = ENVIRONMENT.merge(
        'RUNNER_TEMP' => dir,
        'GITHUB_OUTPUT' => output,
        'CI_QUEUE_TUNNEL' => 'echo tcp://127.0.0.1:%{port}; exec sleep 60',
      )
      assert_output(/Hosting the queue at 127\.0\.0\.1:\d+\./) do
        @host = Actions.host("redis://127.0.0.1:#{echo_port}", env)
      end
      name = File.read(output)[/^name=(.+)$/, 1]
      assert_equal "127.0.0.1:#{name[/\d+\z/]}\n", File.read(File.read(output)[/^path=(.+)$/, 1])

      Actions.stubs(:get).returns(JSON.dump('artifacts' => [{ 'name' => name }]))
      remote = Actions.enter(*Actions.find(env))
      remote.puts('PING')
      assert_equal "PING\n", remote.gets
      remote.close
    end
  end

  def test_host_reports_a_tunnel_that_fails
    skip 'fork is not available' unless Process.respond_to?(:fork)

    Dir.mktmpdir do |dir|
      env = ENVIRONMENT.merge('RUNNER_TEMP' => dir, 'CI_QUEUE_TUNNEL' => 'echo no route to %{port}')
      error = assert_raises(Actions::Error) { Actions.host('redis://127.0.0.1:1', env) }
      assert_match(/The tunnel closed without printing an address\./, error.message)
      assert_match(/no route to \d+/, File.read(File.join(dir, 'ci-queue-actions.log')))
    end
  end

  def test_from_uri_reaches_redis_through_a_passage_process
    Actions.stubs(:verify).with('a-token', anything)
    redis = URI(@redis_url)
    name = "ci-queue-2-127.0.0.1-#{gate_port(redis.port, redis.host)}"
    github = http_port('/token' => { 'value' => 'a-token' }, '/repos' => { 'artifacts' => [{ 'name' => name }] })
    @env = ENVIRONMENT.merge(
      'GITHUB_API_URL' => "http://127.0.0.1:#{github}",
      'ACTIONS_ID_TOKEN_REQUEST_URL' => "http://127.0.0.1:#{github}/token?version=1",
    )
    @env.each { |key, value| ENV[key] = value }

    queue = CI::Queue.from_uri('actions://', CI::Queue::Configuration.new(build_id: '42', worker_id: '1'))
    assert_instance_of CI::Queue::Redis::Worker, queue
    assert_equal "redis://127.0.0.1:#{Actions.passage_port}", queue.send(:redis_url)
    assert_equal 'PONG', queue.send(:redis).ping

    passage = Actions.instance_variable_get(:@passage)
    passage.close_write
    assert_nil passage.gets, 'The passage stops when its standard input closes.'
  end

  private

  def encode(bytes)
    [bytes].pack('m0').tr('+/', '-_').delete('=')
  end

  def token(claims = {}, header = {})
    claims = ENVIRONMENT.transform_keys { |name| name.delete_prefix('GITHUB_').downcase }.merge(
      'iss' => Actions::ISSUER,
      'aud' => 'ci-queue-abc',
      'exp' => Time.now.to_i + 60,
    ).merge(claims)
    header = { 'alg' => 'RS256', 'kid' => 'key-1' }.merge(header)
    signed = [header, claims].map { |part| encode(JSON.dump(part)) }.join('.')
    "#{signed}.#{encode(@key.sign('SHA256', signed))}"
  end

  # Starts a server on a free port, runs the block with it in a thread, and returns the port.
  def listen
    server = TCPServer.new('127.0.0.1', 0)
    @servers << server
    @threads << Thread.new { yield server }
    server.addr[1]
  end

  # Serves JSON by the start of the request's path, as GitHub's API and its OIDC provider do.
  def http_port(routes)
    listen do |server|
      Actions.send(:serve, server) do |client|
        path = client.gets.split[1]
        nil until client.gets == "\r\n"
        body = JSON.dump(routes.find { |prefix, _| path.start_with?(prefix) }.last)
        client.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      end
    end
  end

  def echo_port
    listen { |server| Actions.send(:serve, server) { |client| IO.copy_stream(client, client) } }
  end

  def gate_port(port, host = '127.0.0.1')
    listen { |server| Actions.gate(server, host, port) }
  end
end
