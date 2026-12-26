# Changelog

## [Unreleased]


## [0.6.0]

- Breaking: requires Resque >= 3.1, the first release that stamps every failure with a `failure_id`.
- Breaking: the endpoint now serves tools that change data by default. `retry_failure` re-enqueues jobs and `clear_failure` deletes failure records, and both are on unless the host sets `c.tools`. To keep the endpoint read-only as in 0.5.0, set `c.tools = :read_only`.
- `get_failure` takes an optional `backtrace_limit` (default 30, max 200), so a failure raised deep inside a library can still show the application frames below it.
- `retry_failure` tool: re-enqueue one failed job onto its original queue, addressed by its `failure_id` (`index` is an optional lookup hint), so a shifted list can never retry the wrong job. The record is kept and stamped `retried_at`; `remove: true` deletes it instead. The stamp is written atomically before the job is enqueued, so concurrent calls cannot both enqueue it, and it is taken back if Resque cannot enqueue the job. Already-retried records are refused unless `allow_retried: true`. Failures without a `failure_id` cannot be retried. Needs the Redis or redis_multi_queue failure backend; on the latter the tool requires the same explicit `queue` as the read failure tools.
- `clear_failure` tool: delete one failure record without re-enqueueing its job, addressed by its `failure_id` (`index` is an optional lookup hint). The record is removed by value in one atomic step, so a shifted list can never lose a neighboring record. The response reports the remaining failure count, warns that later indexes moved down by one, and includes `retried_at` if the job had already been retried. `removed.index` is `null` if an identical copy elsewhere in the list was deleted instead. Same backend requirements as `retry_failure`.
- Config: `tools` picks which tools are served: `:all` (default), `:read_only`, or a list mixing those presets with tool names (`[:read_only, :retry_failure]`). Tools left out are not registered, so they are missing from `tools/list` and calling one is a "tool not found" error. Unknown names and an empty list raise `ArgumentError` at boot.
- `list_failures` and `get_failure` return each failure's `failure_id` (`null` on failures recorded before Resque 3.1).
- Failure tools on the redis_multi_queue backend refuse a `queue` that is not a registered failure queue, and recognize that backend also when it is first in `Resque::Failure::Multiple`.

## [0.5.0]

- MCP SDK 1.x support: the `mcp` dependency widens to `>= 0.23, < 2`, admitting the SDK's API-stable 1.x line. No configuration changes; existing deployments behave as before.
- Sessionless 2026-07-28 lifecycle (SEP-2575, needs `mcp >= 1.2`): clients may skip the `initialize` handshake and carry the protocol version per request, and discover the server via `server/discover`. Older `mcp` versions keep serving the handshake lifecycle unchanged.
- Capabilities are now declared explicitly instead of taking the SDK's default, dropping the `listChanged`/`subscribe` notification flags a per-request stateless endpoint cannot push. Empty `prompts`/`resources` capabilities stay declared, so `prompts/list` and `resources/list` keep answering with empty lists.
- `subscriptions/listen` is declined with a correlatable JSON-RPC `-32601` error instead of an opaque `500`: a per-request stateless server has no notification stream to open. The refusal ships with HTTP 200 so clients that only parse successful responses still see it.

## [0.4.0]

- Security: bump the minimum `mcp` dependency to `>= 0.23, < 1` for the DNS-rebinding fix (CVE-2026-63118); `<= 0.22` did not validate `Host`/`Origin` headers on the Streamable HTTP transport. Protection is now on by default, with loopback always allowed.
- Config: `allowed_hosts` and `allowed_origins` for the DNS-rebinding allowlists. `allowed_hosts` defaults to inheriting the host's Rails `config.hosts` string entries, so apps that already configure Rails host authorization need nothing extra; an explicit list replaces it, and `[]` allows loopback only.
- Config: `mcp_transport_options` forwards arbitrary settings to the mcp gem's transport (e.g. `max_request_bytes`); the DNS-rebinding keys always override it, so it can tune but never weaken protection.

## [0.3.0]

- `worker_stats` tool: list registered workers (state, subscribed queues, per-worker processed/failed counts, start time, current job with filtered args preview) with a `state` filter (`working`/`idle`/`all`), global counts including `heartbeat_expired`, and the standard pagination envelope. Workers whose heartbeat is older than `Resque.prune_interval` are flagged as likely dead.
- Parameter filtering: job args in all tool responses are masked with `[FILTERED]` via `ActiveSupport::ParameterFilter` before any preview/truncation. Inherits `Rails.application.config.filter_parameters` by default; `Resque::Mcp.configure { |c| c.filter_parameters = [...] }` replaces the list (`[]` disables).
- Internal: the adapter now returns model objects instead of hashes; raw job args are sealed inside `Models::Job` and only accessible filtered. No change to any tool response.

## [0.2.0]

- `list_failures` tool: page through failed jobs newest-first with compact records (truncated error, args preview, no backtrace); optional `class_name` filter (filtered totals are marked `"total_note": "scan"` and paging must follow the returned `next_offset` cursor).
- `get_failure` tool: full detail for one failed job by list index — complete args (capped at a few KB), exception, backtrace capped at 30 frames with `backtrace_omitted`, worker, retry stamp. Out-of-range indexes answer with the current failure count. On the redis_multi_queue backend both failure tools require an explicit `queue` and answer a dedicated error naming the failure queues when it is missing. Failures are addressed by `index`, not `id` — the position shifts when records are removed.
- `queue_stats` tool: list all queues with sizes, or inspect one queue and page through its pending job payloads (`include_jobs: true`); paginated responses carry a `page` envelope (`total`/`offset`/`limit`/`returned`/`has_more`/`next_offset`), limits above 100 are clamped with an in-band note, and job args are shown as truncated previews.

## [0.1.0]

- Mountable Rails engine serving a stateless MCP Streamable HTTP endpoint (`POST` only; all other verbs answer 405).
- `overview` tool: global Resque health snapshot (pending/processed/failed totals, queue count and sizes, worker counts) with an environment + Redis-target meta footer (Redis credentials stripped).
- Mandatory bearer-token auth: `Resque::Mcp.configure { |c| c.auth_token = … }`; unauthenticated requests get 401 + `WWW-Authenticate: Bearer`, a blank configured token gets 503.
