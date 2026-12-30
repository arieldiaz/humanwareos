# Runtime and deployment

Budget: 1,200 words. Over it, consolidate.

## Gateway continuity

Before designing a runtime change, read the current `docs/runtime.md`. Prefer a switch, then a proven live reload. Keep logic in services or scripts loaded through `current`; OpenClaw patches force a restart. Before merge, report the candidate’s deploy path against the active build using `scripts/openclaw-runtime.sh path`. If restart is required, redesign or explain why neither alternative works and obtain explicit approval before merging.

## Build inputs and output

The clean framework checkout (not pinned by the instance) and private instance supply code, instructions, configuration, routes, service definitions, secret references and data paths, never personal or mutable state. Instance `ops/` is excluded. Each immutable `<runtimeRoot>/runtime/<build-id>` records both revisions, file hashes, versions, creation time and compatibility requirements. Verify and activate atomically; rebuild, never edit in place. The framework owns service implementations and release mechanics. The instance chooses services, routes, ports, paths and secret references. Instance services use stable `current/config/services/` targets.

## Activation

Services point at a stable `current` reference, never a checkout. A deploy builds into a new directory; validates schemas, references, permissions, generated instructions, routes, secret keys, and, under the staged pinned OpenClaw package, the rendered configuration and each gateway plugin; then takes the gentlest fitting path.

The gateway loads its plugins and secret helper from `<runtimeRoot>/gateway-code/<digest>`, named by content, so its configuration changes only when that code does. Comparing the live configuration with the candidate's selects the path:

- **Switch.** Configuration, OpenClaw version, patch set, and plugin packages are unchanged: workspaces are projected and `current` moves. The gateway is read, never written.
- **Reload.** Only settings proven live differ (same-plugin and secret-helper locations, media retention, `sessions_send` thread targets, model routing): the configuration is written and the gateway replaces its plugins. Busy, it logs a deferral, keeps the old code, and applies the change when in-flight work ends; the deploy reports pending, rolling nothing back. A gateway that neither applies nor logs a deferral has refused: the deploy fails and restores configuration, `current`, and workspaces; only a gateway then reporting an unrestorable plugin, or not answering, is restarted and health-checked.
- **Restart.** Everything else, anything unproven, and a stopped or plugin-failed gateway: one bounded stop, package/config/runtime switch, and start through OpenClaw's stock commands. A candidate that cannot open the state and agent databases is refused; one that would migrate them has every database copied after the stop and `doctor --fix --non-interactive` run after the switch. An instance-declared secrets plan writes agent auth stores, which only a stopped gateway accepts: a changed plan list forces this path, takes the same copies, and each plan applies idempotently before the start. Rollback restores the displaced package, configuration, runtime reference, workspace projections, and database copies, rechecks health, and reports a gateway it cannot bring back; data backup is separate.

Each path restarts every running keepalive local service whose files differ and, once builds awaiting pruning outnumber those kept, all predating `current`; a failure is reported, never rolled back. The report names the path and its reasons and, for a switch or reload, the gateway's process, start time, and uptime before and after.

A setting joins the live set only after proof on an isolated gateway. Keep plugins self-contained: the gateway cannot restore one importing outside its directory.

Every deploy consumes a single-use record of operator approval before changing anything and keeps it in the report: scoped to the instance and action, expiring within 30 minutes, with approver, reason, initiating session/thread, pull request, and separate permissions to restart the gateway and to interrupt active sessions. Derive it from task authority under `docs/permission-model.md`, which reserves restart permission for explicit approval; expiry limits execution, not authority, and a replacement may cover an in-scope retry, never broaden it. A restart freeze blocks every deploy. A change needing a restart is refused, nothing changed, unless the record permits one (`--allow-restart`). Active sessions block a restart not approved to interrupt them. Missing, malformed, expired, reused, or unscoped records fail closed.

With that approval the agent runs `scripts/deploy-once.py launch`, whose usage names the approval fields. It records approval, arms a model-free launchd verifier reporting to Slack `ops` (otherwise the initiating channel), and bootstraps `scripts/openclaw-deploy.sh` as a one-shot launchd job outside the gateway's process tree, never via keepalive-inferring `launchctl submit`. That script accepts only the verified supervisor, refuses gateway-descended ancestry, and requires both checkouts clean on `main` at `origin/main` with the requested OpenClaw version matching the pin. The verifier checks completion, revisions, gateway continuity, applied settings and channels. Persist the verdict before delivery; retry unconfirmed sends, never the deploy. Unload exited jobs, keeping plists and logs.

Post-deploy canaries probe channels and run bounded synthetic turns but never restart the production gateway; restart recovery is tested against an isolated gateway.

## Source checkouts and worktrees

[Coding sessions](docs/coding-sessions.md) owns checkouts and worktrees.

## Configuration drift

The private instance manifest is canonical; live service configuration is generated. Shrinking collections require authoritative replacement, not omission under merge semantics; dry-run against live configuration and verify effective readback. A drift checker compares the active runtime manifest and hashes to the expected build and fails on divergence. Editing a live copy without rebuilding is emergency containment and must name an expiring incident patch. One plugin identifier resolves to one path in one build; duplicate plugin copies, mixed worktree paths, and source-checkout paths in service definitions fail validation.

## Boot readiness

The service supervisor distinguishes dependency readiness from process failure: before starting the gateway it verifies network route, DNS, required secret keys, data root, runtime manifest, and channel credentials, and missing readiness waits with bounded backoff and a visible health state rather than crash-looping. The reboot gate verifies host, power, and login state; Tailscale and SSH; DNS and secrets provider; domain frontend and TLS; container/runtime dependencies; gateway stable PID and plugin manifest; every enabled channel adapter connected; both reference agents routable; and one non-mutating surface canary.

An optional adapter is contained only when its failure cannot degrade required channels or the agent core through shared databases, queues, locks, or retry load. Its supervisor uses bounded retries and a circuit breaker and fails closed until repaired or re-enabled. Post-deploy acceptance verifies required-channel health after optional services settle.

## macOS host operations

Routine agent commands run headlessly without Terminal.app. Interactive setup windows have an owning task and close when it finishes; cleanup preserves active jobs and unsaved work and never closes an unowned window. If macOS denies access, report the blocked operation rather than granting a shared interpreter Accessibility or Full Disk Access.

Runtime builds reject service plists with duplicate labels, invalid argument arrays, or relative executable/log paths. Installation verifies executables and reconciles service labels against the generated runtime; upgrade and uninstall touch only product-owned services, retain data, and preserve rollback. Health reporting distinguishes malformed configuration, missing dependencies, and failed jobs. Pruning preserves builds that installed service plists or loaded user jobs reference, deletes none while a declared job predates `current`, and aborts if it cannot read them; service checks report missing executables even for unchanged or stopped keepalive jobs. Desktop cleanup preserves files with a reversible move manifest and verifies afterward; storage pruning requires a backup and restore check. Account separation and privacy grants are owned by [the permission model](docs/permission-model.md).
