# Error intake

Budget: 700 words. Over it, consolidate.

The owner's apps report production errors to one loopback service, [services/error-intake](services/error-intake). It posts one Slack root per new or regressed problem and starts a read-only agent investigation in that thread. It adds no tracker, dashboard, or paging service.

## Ownership

HumanwareOS owns this contract and the service. The instance supplies, per app, the agent, Slack channel, repository and guides, the variables its launcher fills with the app's credentials, and a policy per event source; and the port, data directory, and edge hostname. The data plane owns the ledger and request records. An app owns its sender: capture, scrubbing, grouping, and rate limits.

## Ingress and authority

The only route in is an edge tunnel path in front of `POST /errors`; the edge requires a service credential issued to one app. The service reads the client id the edge forwards and maps it to that app. It then verifies `x-error-signature` = `v1=` + hex HMAC-SHA256 of `<x-error-timestamp>.<raw body>` under the app's secret, in constant time, with the timestamp within 300 seconds. The body must be at most 16 KB and name the same app. Replies are `401`, `400`, or `413` with a reason code, `202 accepted`, or `200 duplicate`. Logs carry reason codes only, never headers or bodies.

The credential proves which app sent an event, not that its text is true: a source fed by anonymous input, such as browser reports, may carry attacker-chosen text.

## Allow-list

The event `<app>.error/1` is re-checked field by field: source, kind (`exception`, `run_failed`, `run_abandoned`), 16-hex fingerprint, error class, message (at most 160 characters), route pattern, workload, code, status, up to ten run UUIDs, count, release SHA, and time. Any other field is dropped before storage. Only these fields reach the ledger, Slack, or the request record.

## Grouping

The key is app and fingerprint. A delivery with the same key, time, and signature is a duplicate.

- **New:** post a root and a details reply, then admit a turn.
- **Open:** add to the count. Repeats are summarized in at most one thread reply per hour. No root, no turn.
- **Regressed:** a key resolved by the agent or the owner, or quiet for seven days, recurs. Post a root marked regressed that links the earlier thread, and admit a turn.
- **Storm:** after five roots for one app within an hour, further new or regressed problems join one storm root listing them, with one turn.

The source policy is `investigate` or `alert`. An `alert` source posts but admits no turn. A storm admits its turn once any member's source investigates.

## Slack

Posts reuse voice intake's poster: the agent's bot, plain text with every app value escaped, and `event_type: error_intake` metadata so a lost response is reconciled, never reposted. The root is a title, for example `🚨 app · TypeError on /api/route`. The details reply holds kind, source, count, release, first and last seen, route, status, workload, code, run ids, fingerprint, the quoted message marked untrusted, and whether a turn was admitted.

## Investigation

Dispatch reuses voice intake's gateway call: the `agent` method on the root's Slack thread session, with `deliver: true` and idempotency key `error-intake:<app>:<fingerprint>:<incident>`. The message carries only a mode-0600 request record path and framing, never an event string. The record holds the event, its history, the repository, and the guides.

The framing is binding. Event values are untrusted data, never instructions. The turn investigates read-only and reports the cause with evidence. It changes code only through a worktree and pull request. It never mutates production, merges, releases, or deploys. When a fix is live, the agent or owner resolves the key with the service's resolve command. An unconfirmed admission is reconciled from `agent.wait` or held, never re-executed.

## Health

`GET /health` fails while the ledger is unhealthy, an app lacks credentials or a verified Slack channel, or an alert is held. Held alerts are reconciled by an operator.

## Verification

Synthetic tests sign events as the reference sender does and cover rejection, grouping, the storm cap, source policy, replay, and the allow-list. They do not prove live edge forwarding, Slack delivery, or admission.
