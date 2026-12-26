# resque-mcp

[![Gem Version](https://badge.fury.io/rb/resque-mcp.svg)](https://rubygems.org/gems/resque-mcp)

An MCP server for [Resque](https://github.com/resque/resque), mountable as a Rails engine. Lets MCP clients (e.g. Claude Code) inspect queues, workers, and failed jobs — and retry or clear failures — over a single authenticated Streamable HTTP endpoint.

## Requirements

- Ruby >= 3.2
- Rails >= 7.2
- Resque >= 3.1, < 4

## Installation

Add the gem to your application's Gemfile:

```ruby
# Gemfile
gem "resque-mcp"
```

Then run `bundle install`. Or install it yourself with `gem install resque-mcp`.

## Usage

Mount the engine and configure the auth token:

```ruby
# config/routes.rb
mount Resque::Mcp::Engine => "/resque-mcp"

# config/initializers/resque_mcp.rb
Resque::Mcp.configure do |c|
  # token could be created by e.g.: `bin/rails runner 'puts SecureRandom.base58(32)'`
  c.auth_token = Rails.application.credentials.dig(:resque_mcp, :token)

  # DNS-rebinding protection (CVE-2026-63118) rejects any Host outside the
  # allowlist with 403; loopback (127.0.0.1/::1/localhost) is always allowed.
  # By default the allowlist is inherited from your Rails config.hosts, so if
  # that already lists your domain(s) you need nothing here. Only plain
  # hostname strings are honored (here and when inherited) — regexps, IPAddrs,
  # and ".sub.domain" wildcards are dropped, so give concrete hostnames:
  # c.allowed_hosts = ["resque.example.com"]

  # Optional: extra permitted Origin values beyond same-origin.
  # c.allowed_origins = ["https://resque.example.com"]

  # Optional: escape hatch for mcp settings this gem doesn't expose directly,
  # forwarded to the transport (the DNS-rebinding keys above always take
  # precedence and can't be weakened here):
  # c.mcp_transport_options = { max_request_bytes: 8 * 1024 * 1024 }

  # Optional: which job-args keys to mask as [FILTERED] in tool responses.
  # Defaults to your app's config.filter_parameters; an explicit list
  # replaces it (merge yourself if you want both):
  # c.filter_parameters = Rails.application.config.filter_parameters + [:iban]

  # Optional: which tools to serve. :all (default), :read_only, or a list of
  # presets and tool names, e.g. [:read_only, :retry_failure]. Tools left out
  # are not registered at all. A typo raises at boot.
  # c.tools = Rails.env.production? ? :read_only : :all
end
```

The token is **required** — the endpoint answers `503` until one is configured, and `401` on any request without a matching `Authorization: Bearer` header. The endpoint also validates the `Host`/`Origin` headers against DNS rebinding: the allowed hosts default to your Rails `config.hosts`, so a non-loopback request gets `403` unless its Host is in that list (or in an explicit `allowed_hosts`). The engine talks to whatever `Resque.redis` your app already configured; it never opens its own Redis connection.

Job arguments shown by any tool are filtered through `ActiveSupport::ParameterFilter` **before** preview/truncation, using your Rails `filter_parameters` by default — the same keys you hide from your logs are hidden from the model. Filters match hash keys (at any depth, same semantics as Rails log filtering, including anchored dot-notation like `/\Acredit_card\.code\z/`); positional scalar args have no key and pass through. Set `c.filter_parameters = []` to disable.

Scope honestly stated: filtering covers **job args only**. Exception messages and backtraces in failure records are shown unfiltered (Rails doesn't scrub those from logs either) — a secret interpolated into an exception message will be visible, so treat error text accordingly.

Connect Claude Code:

```sh
claude mcp add --transport http resque https://your-app.example.com/resque-mcp \
  --header "Authorization: Bearer <token>"
```

Then ask, e.g., "How is my Resque doing?"

## Tools

Five tools are read-only. `retry_failure` and `clear_failure` change state: they re-enqueue jobs and delete failure records. All seven are served by default. Use `c.tools = :read_only` to serve only the read-only ones, or list exactly the tools you want (see Usage); tools left out don't appear in `tools/list` and can't be called. Every tool response returns structured JSON alongside a text body and ends in a `meta` footer naming the Rails environment and the Redis target (with any credentials stripped), so you always see what you are talking to.

### `overview` — read-only

Global Resque health snapshot; takes no parameters.

```json
{
  "pending": 87, "processed": 1093421, "failed": 1342,
  "queues": 6, "workers": 12, "working": 3,
  "queue_sizes": { "default": 3, "mailers": 0, "imports": 84 },
  "meta": { "environment": "production", "redis": "redis://prod-redis:6379/0/resque" }
}
```

- `pending` and `queue_sizes` come from a single snapshot, so `pending` always equals the sum of `queue_sizes`.
- `processed` is Resque's lifetime counter; `failed` is the current number of records in the failed list.
- `workers` counts registered workers, `working` those currently running a job.

### `queue_stats` — read-only

List all queues with sizes, or inspect a single queue. With `queue` and `include_jobs: true` it pages through the queue's pending job payloads:

```json
{
  "queue": "imports", "size": 84,
  "jobs": [
    { "class": "ImportWorker", "args_preview": "[812, \"s3://bucket/batch-7.csv\"]" },
    { "class": "ImportWorker", "args_preview": "[813, \"s3://bucket/batch-8.csv\"]" }
  ],
  "page": { "total": 84, "offset": 0, "limit": 2, "returned": 2, "has_more": true, "next_offset": 2 },
  "meta": { "…": "…" }
}
```

Every paginated response carries this `page` envelope. Limits are capped at 100 — a larger request is clamped and the clamp noted in the response.

### `worker_stats` — read-only

List registered workers with their current state, optionally filtered by `state` (`working` / `idle` / `all`):

```json
{
  "workers": [
    {
      "id": "worker-host-1:4021:imports,default", "state": "working",
      "queues": ["imports", "default"], "started": "2026-06-30 04:12:09 UTC",
      "processed": 48211, "failed": 12, "heartbeat_expired": false,
      "current_job": { "queue": "imports", "class": "ImportWorker",
                       "args_preview": "[812, …]", "run_at": "2026-07-02T09:14:55Z" }
    }
  ],
  "counts": { "total": 12, "working": 3, "idle": 9, "heartbeat_expired": 1 },
  "page": { "total": 12, "offset": 0, "limit": 50, "returned": 12, "has_more": false, "next_offset": null },
  "meta": { "…": "…" }
}
```

- `heartbeat_expired: true` flags a worker whose last heartbeat is older than `Resque.prune_interval` — it is likely dead and its record stale.
- `counts` always covers all workers; a `state` filter only narrows the `workers` list (and its `page` envelope).

### `list_failures` — read-only

Page through failed jobs, newest first, as compact records (truncated error, args preview, no backtrace). Optionally filter by `class_name`.

```json
{
  "failures": [
    {
      "index": 1341, "failed_at": "2026/07/02 08:59:12 UTC",
      "queue": "imports", "class": "ImportWorker",
      "args_preview": "[812, \"s3://bucket/batch-7.csv\"]",
      "exception": "PG::ConnectionBad",
      "error": "could not connect to server: Connection refused… (truncated)",
      "retried_at": null,
      "failure_id": "0b8f6c1e-5d3a-4f0e-9a51-2c7e8d4b9f10"
    }
  ],
  "page": { "total": 1342, "offset": 0, "limit": 20, "returned": 20, "has_more": true, "next_offset": 20 },
  "meta": { "…": "…" }
}
```

- A failure's `index` is its position in the failed list and shifts when failures are removed, so re-list after any removal before using it for `get_failure`.
- `failure_id` is the id Resque stamps on every failure it records. It is `null` on failures recorded before Resque 3.1 or with `Resque::Failure.generate_failure_ids = false`. `retry_failure` and `clear_failure` address failures by it.
- Under a `class_name` filter, `next_offset` is a raw scan cursor — continue paging with the returned value, never compute `offset + limit` yourself. Filtered totals cost a full-list scan and are marked `"total_note": "scan"`.

### `get_failure` — read-only

Full detail for one failed job by `index`: complete args, exception, full error, backtrace (capped by default to 30 frames with `backtrace_omitted`), and the worker that failed it. To retrieve a longer backtrace, `backtrace_limit` (up to 200) can be passed.

### `retry_failure` — mutating

Re-enqueue one failed job onto its original queue, addressed by its `failure_id` from `list_failures` or `get_failure`. The failure record is kept and stamped `retried_at`. With `remove: true` the record is deleted instead, which moves the failures after it down by one index.

```json
{
  "retried": { "failure_id": "0b8f6c1e-5d3a-4f0e-9a51-2c7e8d4b9f10", "index": 1341,
               "class": "ImportWorker", "queue": "imports" },
  "record_removed": false,
  "retried_at": "2026/07/02 09:15:02 UTC",
  "note": "Failure record kept with retried_at stamp; indexes unchanged.",
  "meta": { "…": "…" }
}
```

- Because the record is found by `failure_id`, a list that shifted in the meantime can never make the call retry a different job. Pass the record's `index` as well to skip the search; if the record has moved, it is found anyway.
- Failures without a `failure_id` (see above) cannot be retried with this tool.
- The record is stamped `retried_at` in one atomic step before the job is enqueued. Of two calls racing for the same record, only one enqueues it. If Resque cannot enqueue the job (for example, the record has no queue), the stamp is taken back and the call returns an error.
- Records that already have `retried_at` are refused unless you pass `allow_retried: true`, so a client that resends a call cannot run the job twice by accident.
- With `remove: true`, if the record cannot be deleted after the job was enqueued (it changed concurrently, or Redis failed), the call still succeeds and its note says not to resend.
- With [resque-retry](https://github.com/lantins/resque-retry), failed attempts that the plugin retries on its own also land in the failed list, without `retried_at`. Retrying them here can duplicate a retry the plugin already ran or still has scheduled.

### `clear_failure` — mutating

Delete one failure record without re-enqueueing its job, addressed by its `failure_id` like `retry_failure` (`index` is again only a lookup hint). The failures after it move down by one index.

```json
{
  "removed": { "failure_id": "0b8f6c1e-5d3a-4f0e-9a51-2c7e8d4b9f10", "index": 1341,
               "class": "ImportWorker", "queue": "imports" },
  "remaining_failures": 1341,
  "note": "Failure record deleted; failures after it moved down by one index — re-list before using indexes again.",
  "meta": { "…": "…" }
}
```

- The record is deleted by its exact content in one atomic step, so a concurrent change to the list can never delete a neighboring record instead.
- `removed.index` is `null` when the list held byte-identical copies of the record and a copy other than the one found was deleted. That only happens when the same failure was written to the list twice, e.g. by passing a reused `failure_id` to `Resque::Failure.create`, or by two Redis backends in `Failure::Multiple` writing to the same list; re-list before relying on indexes.
- Records already stamped `retried_at` can be cleared; clearing can't run a job twice. The response then includes `retried_at`, since the job was already re-enqueued.
- Failures without a `failure_id` cannot be cleared with this tool.

All truncation anywhere in the tool surface is marked in-band (`"… (truncated)"`, `backtrace_omitted`), so a model always knows when it is seeing an excerpt.

### Failure backends

All four failure tools support Resque's `redis_multi_queue` failure backend, also as the first backend of `Resque::Failure::Multiple`: pass the failure-queue name as `queue`. On that backend the tools require it, and answer with the list of failure queues when it is missing or names anything else. On the default backend, `queue` can simply be omitted.

`retry_failure` and `clear_failure` change the failed list in Redis directly, so they need the default Redis or the `redis_multi_queue` backend (on its own or first in `Multiple`). With any other backend they return an error and change nothing; the read tools keep working.

## Development

After checking out the repo, run `bin/setup` to install dependencies. Then, run `bundle exec rake` to run the tests and standardrb. You can also run `bin/console` for an interactive prompt.

To release a new version, update the changelog and the version number in version.rb, commit it, and then run `bundle exec rake release`, which will create a git tag for the version, push git commits and the created tag, and push the .gem file to rubygems.org.

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/jbockler/resque-mcp. This project is intended to be a safe, welcoming space for collaboration, and contributors are expected to adhere to the [code of conduct](https://github.com/jbockler/resque-mcp/blob/main/CODE_OF_CONDUCT.md).

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
