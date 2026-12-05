## Installation

Add this line to your application's Gemfile:

```ruby
gem 'ci-queue'
```

And then execute:

    $ bundle

Or install it yourself as:

    $ gem install ci-queue

## Usage

### Supported CI providers

`ci-queue` automatically infers most of its configuration if ran on one of the following CI providers:

  - Buildkite
  - CircleCI
  - Travis
  - Heroku CI
  - Semaphore 2

If you are using another CI system, please refer to the command usage message.

### Minitest

Assuming you use one of the supported CI providers, the command can be as simple as:

```bash
minitest-queue --queue redis://example.com run -Itest test/**/*_test.rb
```

Additionally you can configure the requeue settings (see main README) with `--max-requeues` and `--requeue-tolerance`. Worker-health circuit breakers are available through `--max-consecutive-failures` and `--max-consecutive-requeues`.

#### Lazy loading (opt-in)

By default, all test files are loaded upfront before any tests run. Lazy loading changes this
so that test files are loaded on-demand as each test is dequeued, reducing peak memory usage.
This is supported only by `minitest-queue` (not `rspec-queue`).

```bash
minitest-queue --queue redis://example.com --lazy-load run -Itest test/**/*_test.rb
```

The leader discovers tests from the provided files, streams them to Redis in batches, and
workers start running tests as soon as the first batch arrives. Each worker only loads the
test files it actually needs.

In lazy-load mode, test files are not loaded at startup. If your test suite requires a boot
file (e.g., `test/test_helper.rb` for Rails), specify it so all workers load it before
running tests.

**CLI flags:**

| Flag | Description |
|---|---|
| `--lazy-load` | Enable lazy loading mode |
| `--lazy-load-stream-batch-size SIZE` | Number of tests per batch streamed to Redis (default: 5000) |
| `--lazy-load-stream-timeout SECONDS` | Max time for the leader to finish streaming (default: 300s or `--queue-init-timeout`, whichever is larger) |
| `--test-files FILE` | Read test file paths from FILE (one per line) instead of positional args. Avoids ARG_MAX limits for large suites (36K+ files). |

**Environment variables:**

| Variable | Description |
|---|---|
| `CI_QUEUE_LAZY_LOAD=1` | Enable lazy loading (equivalent to `--lazy-load`) |
| `CI_QUEUE_LAZY_LOAD_STREAM_BATCH_SIZE=N` | Same as `--lazy-load-stream-batch-size` |
| `CI_QUEUE_LAZY_LOAD_STREAM_TIMEOUT=N` | Same as `--lazy-load-stream-timeout` |
| `CI_QUEUE_LAZY_LOAD_TEST_HELPERS=path` | Comma-separated list of helper files to load at startup on all workers (e.g., `test/test_helper.rb`). No CLI equivalent. |

Backward-compatible env var aliases: `CI_QUEUE_STREAM_BATCH_SIZE`, `CI_QUEUE_STREAM_TIMEOUT`, `CI_QUEUE_TEST_HELPERS`.

When `CI_QUEUE_DEBUG=1` is set, file loading stats are printed at the end of the run.

#### Preresolved test names (opt-in)

For large test suites, you can pre-compute the full list of test names on a stable branch
(e.g., `main`) and cache it. On feature branches, ci-queue reads test names from the cache
instead of loading all test files to discover them. This eliminates the upfront discovery
cost and implies lazy-load mode for all workers.

```bash
minitest-queue --queue redis://example.com run \
  --preresolved-tests test_names.txt \
  -I. -Itest
```

The file format is one test per line: `TestClass#method_name|path/to/test_file.rb`.
The pipe-delimited file path tells ci-queue which file to load when a worker picks up that test.
The leader streams entries directly to Redis without loading any test files.

**Reconciliation**: The cached test list may become stale when test files change between
the cache build and the branch build (methods added, removed, or renamed). To handle this,
pass `--test-files` with a list of changed test files. The leader will discard preresolved
entries for those files and re-discover their current test methods by loading them:

```bash
minitest-queue --queue redis://example.com run \
  --preresolved-tests cached_test_names.txt \
  --test-files changed_test_files.txt \
  -I. -Itest
```

Note: `--test-files` serves double duty. In plain lazy-load mode it provides the list of
test files to discover. In preresolved mode it acts as the reconciliation set.

**Stale entry handling**: Even with reconciliation, some preresolved entries may refer to
test methods that no longer exist (e.g., a helper file changed the set of dynamically
generated methods). By default, these cause an error on the worker. To skip them gracefully
as `Minitest::Skip` instead, set:

| Variable | Description |
|---|---|
| `CI_QUEUE_SKIP_STALE_TESTS=1` | Report stale preresolved entries as skips instead of errors. No CLI equivalent. |

**CLI flags:**

| Flag | Description |
|---|---|
| `--preresolved-tests FILE` | Read pre-computed test names from FILE. Implies `--lazy-load`. No env var equivalent. |
| `--test-files FILE` | In preresolved mode: reconciliation set of changed files to re-discover. |

If you'd like to centralize the error reporting you can do so with:

```bash
minitest-queue --queue redis://example.com --timeout 600 report
```

The runner also comes with a tool to investigate leaky tests:

```bash
minitest-queue --queue path/to/test_order.log --failing-test 'SomeTest#test_something' bisect -Itest test/**/*_test.rb
```

#### Parallel worker metadata

Each result is stamped, as it is recorded in the process that ran the test, with:

- `parallel_worker_pid`: the pid of the process that ran the test.
- `parallel_worker_test_index`: a 0-based monotonic counter of results recorded by that process (requeued executions get their own index). Restarts at 0 in each forked process.
- `parallel_worker_id`: an identifier injected by the embedding environment (e.g. a Rails parallel-testing worker number); `nil` when not applicable.

All three fields are included (nil-safe) in `log/test_data.json` emitted by the test data reporter, making per-worker-process execution order reconstructable downstream (`PARTITION BY parallel_worker_id, parallel_worker_pid ORDER BY parallel_worker_test_index`).

The worker id can be provided either programmatically or via the environment:

```ruby
Minitest::Queue.parallel_worker_id = 3
```

| Variable | Description |
|---|---|
| `CI_QUEUE_PARALLEL_WORKER_ID=N` | Sets `parallel_worker_id` for results produced by this process. Read once per process; the setter takes precedence. |

Stamping is first-writer-wins. When ci-queue runs tests in-process (the normal
`minitest-queue` flow), results are stamped automatically as they are recorded.
Embedding environments that run tests in forked workers and transport results to
another process (e.g. over DRb to a central reporting server) must stamp in the
worker **before** sending:

```ruby
# in the forked worker, after running the test and before the DRb send
Minitest::Queue.stamp_parallel_worker_metadata(result)
```

Otherwise the automatic stamp during reporting would capture the reporting
process's pid and an arrival-order index interleaved across workers. Pre-stamped
results pass through reporting untouched.

Notes:

- `parallel_worker_id` identifies a forked test process *inside* one queue worker.
  It is unrelated to ci-queue's own `--worker` / `CI::Queue::Configuration#worker_id`,
  which identifies the whole queue worker (typically one CI job).
- The payload intentionally carries no build/job identity — like every other field
  in `log/test_data.json`, scoping to a build/job (e.g. a `job_id` column making
  `(job_id, parallel_worker_id, parallel_worker_pid)` unique across a build) is
  expected to be attached by whatever pipeline ingests the file.
- Stamping is mutex-guarded, so indexes are unique and gap-free even when results
  are recorded from multiple threads. However, per-worker order reconstruction is
  only meaningful with process-based (forked) workers: under thread-based
  parallelization all threads share one `(parallel_worker_id, parallel_worker_pid)`
  partition and the index reflects record order across threads.
- This applies to minitest-queue only; rspec-queue does not emit these fields.

### RSpec [DEPRECATED]

The rspec-queue runner is deprecated. The minitest-queue runner continues to be supported and is actively being improved. At Shopify, we strongly recommend that new projects set up their test suite using Minitest rather than RSpec.

Assuming you use one of the supported CI providers, the command can be as simple as:

```bash
rspec-queue --queue redis://example.com
```

If you'd like to centralize the error reporting you can do so with:

```bash
rspec-queue --queue redis://example.com --timeout 600 --report
```

#### Limitations

Because of how `ci-queue` executes the examples, `before(:all)` and `after(:all)` hooks are not supported. `rspec-queue` will explicitly reject them.

### Worker circuit breakers

Both runners support two independent, disabled-by-default circuit breakers:

- `--max-consecutive-failures MAX` stops a worker after `MAX` consecutive final test failures.
- `--max-consecutive-requeues MAX` stops a worker after `MAX` consecutive failures were accepted for requeueing.

The requeue count is local to each worker and resets whenever that worker produces any non-requeued result, including a pass, skip, ignored flaky result, or final failure. An accepted requeue neither increments nor resets the consecutive-final-failure count. Requeue attempts rejected because of an ownership race or an exhausted retry budget follow the final-failure path and do not increment the requeue count.

For example:

```bash
minitest-queue --max-consecutive-requeues 10 --queue redis://example.com run test/**/*_test.rb
rspec-queue --max-consecutive-requeues 10 --queue redis://example.com
```

The breaker can also be configured programmatically:

```ruby
CI::Queue::Configuration.new(max_consecutive_requeues: 10)
# or
config.max_consecutive_requeues = 10
```

### GitHub Actions Without a Redis Server

On GitHub Actions, one job of the workflow can host Redis for the others, so that the queue needs no Redis server outside of the workflow run. That job runs Redis as a service container, opens a TCP tunnel to it, and publishes the tunnel's address in the name of a workflow artifact. Workers given the `actions://` queue URL find that artifact and connect through the tunnel.

```yaml
permissions:
  actions: read
  contents: read
  id-token: write

jobs:
  queue:
    runs-on: ubuntu-latest
    services:
      redis:
        image: redis
        ports: ['6379:6379']
    steps:
      - uses: actions/checkout@v7
      - uses: ruby/setup-ruby@v1
        with:
          bundler-cache: true
      - id: host
        run: bundle exec ci-queue-actions host redis://localhost:6379
      - uses: actions/upload-artifact@v7
        with:
          name: ${{ steps.host.outputs.name }}
          path: ${{ steps.host.outputs.path }}
      - run: bundle exec minitest-queue --queue redis://localhost:6379 --build ${{ github.run_id }}-${{ github.run_attempt }} --timeout 600 report
      - if: always()
        run: bundle exec ci-queue-actions wait
        env:
          GITHUB_TOKEN: ${{ github.token }}

  test:
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      matrix:
        worker: [1, 2, 3]
    steps:
      - uses: actions/checkout@v7
      - uses: ruby/setup-ruby@v1
        with:
          bundler-cache: true
      - run: bundle exec minitest-queue --queue actions:// --build ${{ github.run_id }}-${{ github.run_attempt }} --worker ${{ matrix.worker }} run -Itest test/**/*_test.rb
        env:
          GITHUB_TOKEN: ${{ github.token }}
```

The `report` step keeps the hosting job running until every test has run, and the `wait` step after it until the other jobs of the run finish, for up to 10 minutes, because workers still write their results after their last test. Hosting takes a Ruby that can fork, so not TruffleRuby. Workers wait up to 10 minutes for the artifact, which they list with `GITHUB_TOKEN` and the `actions: read` permission.

Anyone can connect to the tunnel, and anyone who can see the run can read its address, so a gate in front of Redis lets a connection through only when it answers a new challenge with an OIDC token that GitHub issued to a job in the same attempt of the same run, which takes the `id-token: write` permission. The gate does not encrypt the connection: whoever runs the tunnel server can read and change the queue's traffic. Any job of the run with that permission can reach the queue, so do not run untrusted code in the run. Pull requests from forks cannot request OIDC tokens, so their workers cannot connect.

The tunnel is a free [Pinggy](https://pinggy.io) TCP tunnel over `ssh`, which lasts 60 minutes. Set `CI_QUEUE_TUNNEL` in the hosting step to use another one: a command that prints a `tcp://host:port` address, in which `%{port}` is replaced with the local port to expose. The hosting step logs to `$RUNNER_TEMP/ci-queue-actions.log`.

Each attempt of a run has its own Redis server, so re-run all jobs rather than only the failed ones.

## Releasing a New Version

After merging changes to `main`, follow these steps to release and propagate the update:

1. **Bump the version** in `ruby/lib/ci/queue/version.rb`:

    ```ruby
    VERSION = '0.XX.0'
    ```

2. **Update `Gemfile.lock`** by running `bundle install` in the `ruby/` directory (or manually updating the version string in `Gemfile.lock` if native dependencies prevent `bundle install`).

3. **Commit and merge** the version bump to `main`. ShipIt will automatically publish the gem to RubyGems.

4. **Update dependent apps/zones**: Any application that depends on `ci-queue` (e.g. via its `Gemfile`) needs to pick up the new version by running:

    ```bash
    bundle update ci-queue
    ```

    This updates the app's `Gemfile.lock` to reference the new `ci-queue` version. Commit the updated `Gemfile.lock` and deploy.

## Custom Redis Expiry

`ci-queue` expects the Redis server to have an [eviction policy](https://redis.io/docs/manual/eviction/#eviction-policies) of `allkeys-lru`.

You can also use `--redis-ttl` to set a custom expiration time for all CI Queue keys, this defaults to 8 hours (28,800 seconds)

## Redis over TLS

Use a `rediss://` queue URL to connect to Redis over TLS. The server certificate and hostname are verified using the system's trusted CAs.

> **Upgrading from 0.99.0 or earlier:** those versions did not verify certificates for `rediss://` URLs. If your Redis presents a self-signed or otherwise untrusted certificate, connections now fail with `certificate verify failed`. Workers treat this like an unreachable Redis: they report `Ran 0 tests` and exit successfully, and the error only surfaces when `report` fails with `Redis::CannotConnectError`. Trust the issuing CA or opt out as described below.

If your Redis server presents a certificate signed by a private CA, point OpenSSL at that CA (for example with `SSL_CERT_FILE=/path/to/ca.pem`).

If your hosted Redis only offers a self-signed certificate that can't be verified, you can opt out of verification with `CI_QUEUE_REDIS_SSL_VERIFY=0` (or `CI::Queue::Configuration#redis_ssl_verify = false`). The connection stays encrypted, but the server isn't authenticated, so anyone who can intercept traffic between your CI workers and Redis can impersonate the server and read the credentials in the queue URL. Only use this when you accept that risk.

| Environment variable | Description |
|---|---|
| `CI_QUEUE_REDIS_SSL_VERIFY=0` | Disable TLS certificate verification for `rediss://` connections. Defaults to enabled. No CLI equivalent. |
