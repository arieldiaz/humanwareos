# Getting Started

This guide creates one HumanwareOS installation and verifies a real conversation through a channel adapter. The finish line is an agent whose identity survives model, harness, interface, and host changes because those concerns are configured separately.

Budget: 1,000 words.

## 1. Prepare the host and accounts

The reference host is an always-on Apple Silicon Mac. You need Git, `jq`, a supported model or subscription, a secrets manager, and a channel. GitHub CLI is recommended for the private instance. Slack plus OpenClaw is the supported first channel; neither is part of the core architecture.

For the complete reference setup, add a Cloudflare-managed domain. Its public half can describe the system or publish selected artifacts. Its private half can expose status, usage, tokens, design review, and artifact modules from the local host. A later cloud deployment uses the same route manifest.

## 2. Create the three sources

Run the installer from a HumanwareOS checkout:

```bash
./install.sh /absolute/path/to/my-instance --repo OWNER/my-instance
```

It creates or resolves a HumanwareOS checkout, a configuration-only private instance repository, an external data plane, and a generated runtime root with the active `current` symlink. [System boundaries](system-boundaries.md) defines what each holds. The installer validates those boundaries and prints the exact paths.

## 3. Configure the first agent

Edit the private instance, not the framework. Start with one agent overlay under `agents/`, and keep it narrow: local role, private relationships, approved tone differences, and trust limits. Generic identity behavior belongs upstream in HumanwareOS. Personal facts and evolving context belong in the data plane.

Fill the compact memory index at `<DATA_ROOT>/current/memory/index.md`. Do not commit it.

The instance's `runtime/profiles.json` separates identity from execution: it selects from the framework catalog in `runtime/profile-catalog.json` and changes a profile only through an explicit instance override. Give each equivalent agent the same allowed profiles unless a documented trust boundary requires a difference. The selected default profile is rendered directly into the agent configuration before activation. Cursor CLI, Codex app-server, native OpenClaw, ACP, OpenCode, and Pi are supported profiles rather than permanent identities; runtime simplicity or an integration refactor never selects the default implicitly. See [Channels, agents, and execution profiles](channel-runtime.md) for the policy contract.

Validate the configuration and build a new runtime:

```bash
/absolute/path/to/humanwareos/scripts/validate-instance.sh /absolute/path/to/humanwareos /absolute/path/to/my-instance
/absolute/path/to/humanwareos/scripts/build-runtime.sh /absolute/path/to/humanwareos /absolute/path/to/my-instance --activate
```

## 4. Establish secrets without secret files

Doppler is the reference provider. The instance stores provider and key identifiers only. A background service may keep one mode-600 bootstrap token outside Git and use it to hydrate its environment at launch. Never put real values in `.env`, JSON configuration, instructions, logs, memory, commits, or chat.

Prove both access and isolation: each intended consumer can read the key names it needs, and cannot read the other scope. The scopes are `system` (shared infrastructure) and `agents` (agent-facing keys, each agent's own under an uppercase agent-name prefix); a secret id is `<scope>/<KEY>`.

## 5. Install the runtime controller

OpenClaw is the current native runtime. Install the current stable release using its official instructions, then configure its workspace and instruction paths from the generated runtime's `current` link. Do not point a daemon at a feature worktree or mutable repository checkout.

For each OpenClaw agent, render the harness-required context files into the immutable runtime and materialize byte-identical regular-file projections with `scripts/materialize-openclaw-workspaces.mjs`; OpenClaw deliberately rejects workspace symlinks during prompt assembly. A generated `MEMORY.md` bridge file names the scoped data-plane projection without copying personal facts, while the instance indexes those canonical paths for recall. The materializer archives replaced bootstrap files and supports transactional restore.

Verify provider login and local execution before adding a channel. The agent should be able to state its framework identity, private overlay, selected execution profile, and data root from the assembled runtime.

## 6. Add Slack as the first adapter

Create one Slack app/account for each durable agent, use Socket Mode, and store credentials in the secrets provider. Set `channels/slack.json` to enabled only after credential probes pass. The adapter owns transport; OpenClaw owns thread routing; HumanwareOS owns reply and lifecycle semantics.

Restart the controller cleanly and verify the entire path:

```text
Slack inbound → adapter → OpenClaw → identity → execution profile → tool or data access → Slack thread reply
```

A running process is not proof. Send a mention, require one harmless memory read and one harmless local command, and confirm the reply lands in the same thread for every configured agent.

## 7. Add the domain surface

Configure `surfaces/domain.json` in the instance. The framework supplies module contracts and the frontend shell. The instance supplies the public and private origins, enabled routes, data selectors, deployment adapter, and network policy.

Verify public routes from the public internet and private routes from the approved private network. Status, usage, token, design, and artifact modules must render degraded states when an upstream source is unavailable; one failing module must not take down the shell.

## 8. Make reboot readiness a release gate

Every daemon reads the immutable runtime through `current`, waits for network and DNS readiness, receives credentials at launch, writes logs outside source repos, and has a bounded restart policy. Disable interactive desktop dependencies and unrelated login items on a headless host.

For a dedicated Mac, the instance may opt out of boot-volume Spotlight indexing with [ops/macos/spotlight.sh](ops/macos/spotlight.sh): `status` reads current settings, `off` previews, and `off --apply` changes and verifies both boot volumes. Authenticate once with `sudo -v` in the same local terminal before applying; only `mdutil` is elevated. Undo with `on --apply`. Indexed Finder/Spotlight file search is lost while disabled; this does not disable every app's search service. This is an explicit host setup step, not a gateway restart, recurring job, or default for personal laptops. Keep macOS security services and the login session required by user LaunchAgents; shut down development simulators only when their owning task is finished.

Test a real reboot. Acceptance requires SSH, the runtime controller, each enabled channel account, the domain surface, and its upstream health checks to recover without logging into a GUI, unlocking a keychain by hand, restoring an application session, or editing a checkout.

## 9. Operate without drift

Framework and instance changes follow [Coding sessions](coding-sessions.md) through pull request, CI, and squash-merge; a framework merge then deploys, and an instance merge builds and activates a new runtime.

Data change: append an event or version a workspace object → update a current projection when useful. No pull request is required.

Rollback changes only the runtime `current` symlink to a previously verified build. It never rewrites source or deletes data.
