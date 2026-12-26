# HumanwareOS permission model

Status: v0.1. Budget: 1,400 words. Applies to agents, harnesses, connectors, host services, and operating-system privacy grants.

## Decision

HumanwareOS owns the explanation and review of every capability used on a person's machines. Operating-system dialogs are enforcement surfaces, not the source of truth. A grant is acceptable only when a human can answer, in plain language: **who is asking, what exact capability they want, what they will use it for, what data or device is in scope, and when it will be reviewed.**

An opaque runtime label such as `node`, `python`, `bash`, or `osascript` is never an acceptable HumanwareOS-facing identity. When the operating system cannot display the owning product, HumanwareOS resolves the executable to the owning service and presents that owner alongside the raw system identity. A native signed component is preferred when a persistent process genuinely needs a privacy grant; blanket grants to a shared runtime are denied.

## Permission record

Every requested or existing capability has one canonical record with these fields:

- **Actor:** stable HumanwareOS identity, such as `OpenClaw Gateway`, `HumanwareOS Capture`, a browser, or the operating system's remote-login service.
- **System identity:** executable path, bundle identifier, signing identity, service-manager label, and parent process. This is evidence, not the display name.
- **Capability:** the user-legible action, such as `control the interface`, `record the screen`, `read protected files`, `discover devices nearby`, or `reach devices on the local network`.
- **Scope:** the narrowest data, folders, devices, applications, accounts, or network segment involved.
- **Purpose:** one sentence naming the feature that breaks if denied. “Required for operation” is not a reason.
- **Decision:** `allow`, `deny`, `allow while in use`, or `remove`.
- **Authority:** who approved it and where the decision was made.
- **Evidence:** first request, last use, owning process, and the verification that proved the feature needs it.
- **Review:** expiration or next review date. Persistent high-impact grants are reviewed quarterly and after any runtime or signing change.

## Capability classes

1. **Observe** — read non-sensitive operational state. Default allow when local and auditable.
2. **Read private data** — protected files, contacts, calendars, photos, mail, browser secrets. Default deny; require item or domain scope.
3. **Capture** — screen, system audio, microphone, camera. Allow only to a named capture feature, visibly invoked or explicitly always-on.
4. **Control** — Accessibility, Automation, application management, synthetic input. High impact; allow only to a named, signed owner with a tested revoke path.
5. **Reach** — Bluetooth, local network, inbound listeners, external services. Default deny until the destination or device and feature are named.
6. **Administer** — Full Disk Access, system settings, software install or delete, SSH. Exceptional; no shared interpreter or general runtime receives this class.

## Ask format

HumanwareOS asks in one consistent shape:

> **HumanwareOS Capture wants to record the screen**  
> To let your agent inspect a window during a desktop task you explicitly requested. Applies only to the current computer session. No background use. Review quarterly. **Allow / Deny**

The name states the owner, the verb states the capability, and the reason states the user-visible feature. Product names, feature names, and reasons remain stable across chat, the security inventory, setup documentation, and the operating system where the platform permits it.

## Conversation authority

Human approval belongs to the agreed outcome, not each tool call or delivery step. An explicit “yes” approves the proposal it answers. “Ship it”, “merge”, “deploy”, and “fix everything” mean the same thing: complete the agreed work end to end, through implementation, verification, merge, deploy, proof that it is live, and recovery within that scope. Merge and deploy are never separate approvals. Carry that authority across turns, workers, CI waits, and retries; do not ask again merely because the task reaches another step. A request limited to investigation, a draft, or a pull request stops before merge. Completed-task approval does not authorize unrelated work or later releases.

Ask again only for a material change in scope, risk, cost, privacy access, or disruption not covered by the decision, or when the human revokes or explicitly limits it. Before asking, inspect the current task's existing authorization and finish independent authorized work. Name the uncovered action and changed consequence; do not repeat an approval request for an unchanged outcome.

Task authority does not bypass execution-profile boundaries, operating-system grants, required reviews, tests, restart freezes, or other enforcement. If a harness produces a technical approval request, the control plane resolves it from existing authority where supported or presents the exact actor, capability, scope, and consequence that still needs a human decision. Never invent approval after failure or treat conversation as a substitute for an enforceable grant. [Runtime and deployment](docs/runtime.md) owns deploy approval records; those records implement task authority, not a fresh conversational decision for every step. A gateway restart is the one exception, because it interrupts sessions: only the human's explicit approval of that restart permits it, and no other request implies it. Follow the gateway continuity check in [Runtime and deployment](docs/runtime.md) before merge. If activation unexpectedly requires an unapproved restart, leave production unchanged, report the discrepancy and revisit the design.

## Surfaces and privacy

An instance's private security surface is the canonical human-readable inventory. It shows one row per Actor × Capability, the current decision, reason, scope, evidence, and review date. Raw operating-system rows remain available behind each record for diagnosis. New or changed grants appear in a recurring security diff and any unexplained grant is a finding, not a silent count.

Public HumanwareOS documentation explains the model and examples but never exposes an instance's installed applications, paths, hostnames, or grant history.

## Clean-identity migration

1. Inventory current operating-system grants and resolve each raw client to a live process, persistent service, signing identity, and HumanwareOS actor.
2. Remove stale disabled rows and revoke grants with no verified feature dependency.
3. Package persistent privileged features as narrowly scoped, signed components. Do not merely rename or copy a runtime binary: identity must survive upgrades and be verifiable by code signature.
4. Reset the old runtime-scoped grants, request only the capabilities each component needs, and verify the user-visible operating-system names.
5. Capture every relevant permissions pane after restart and compare it with the canonical inventory.

## macOS account tiers (proposed deployment model)

Use a human-controlled maintenance administrator and a standard operator account for daily agent execution. “Super admin” means the maintenance role, not an enabled root login. The administrator performs explicitly approved installation and recovery; it has no routine browsing, mail, agent sessions, or inherited browser profile. The operator has only task-scoped files, dedicated browser profiles ([Browser work](browser.md)), and individually justified application grants; no admin membership or passwordless sudo. An agent name is not a security boundary: execution account, signed process identity, and enforced capabilities are.

A standard account still has its own login keychain. “Browser access but no keychain” is not an account checkbox: browser cookies and saved sessions are credentials too. Keep personal keychains and profiles out of the operator account, use the protected secret broker for named task credentials, and verify both filesystem isolation and application access. No-browser administration is a usage policy unless a separately tested enforcement mechanism implements it; administrators can change machine policy. Account separation does not defeat a malicious administrator.

Before migration, record current service UIDs, file ownership, privacy grants, login items, remote access, backup/restore, and recovery access. Stage the operator, migrate only approved data, reinstall user-scoped services, and test reboot, browser, secret access, denied cross-account access, and rollback. Preserve the existing administrator until recovery is proven. Creating accounts, changing ownership, revoking grants, and switching production execution require a separate concrete migration review; this design does not perform those actions.

Permission review binds each macOS prompt to the permission record above. Show the human-facing service name plus the actual signed bundle/executable and requested capability; never relabel a generic runtime as if that supplied isolation. A denied request remains denied until the human grants it through macOS. Capture the observed dialog identity during acceptance, not merely the intended application name.
