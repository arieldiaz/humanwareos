# Agent context hierarchy

This specification defines which context can direct an agent, which context can only inform it, and where each source lives after framework, instance, data, and runtime are separated.

Budget: 1,500 words. Over it, consolidate.

## Authority stack

An agent receives four ordered layers. A lower layer may narrow a higher one only at a declared extension point. It may never contradict it.

### Layer 1 — framework rules

`AGENTS.md` is the constitution shared by every HumanwareOS installation. It defines hard safety, ownership, verification, privacy, and working-process boundaries. Agents may propose a diff; only reviewed framework changes alter it.

### Layer 2 — framework domain specifications

Each `docs/*.md` file owns one reusable subject, such as replies, permissions, channels, data, runtime, or domain surfaces. Layer 1 points to the owning specification and does not restate it.

### Layer 3 — identity template plus instance overlay

HumanwareOS supplies durable identity templates such as Liv and Max. The private instance may add a person's chosen name, voice preference, memory scope, channel account, and narrower authority. An overlay cannot restate or weaken framework rules.

Harness, model, reasoning, permissions, and working directory are execution-profile fields. They are not identity facts.

### Layer 4 — current memory projection

The data plane supplies concise non-normative context: active facts, decisions, project state, and references to evidence. Memory can inform judgment but cannot establish a rule. Contradictory memory is stale data to correct, never a policy tiebreaker. One projection is loaded every turn: `current/memory/portrait.md`, a short portrait of the human, which workspace materialization appends to each root agent's `USER.md`. It describes the reader, adds no rules, and never enters a repository or the runtime build.

The human's current task instructions override ordinary style and workflow defaults. Privacy, security, data scope, and authorization boundaries remain binding; historical memory cannot override the current request.

## Skills are procedures

`skills/*/SKILL.md` files are optional procedures invoked for a bounded task. A skill may sequence work, name evidence to inspect, and define a completion condition. It may not establish global policy, copy a domain rule, define reply or lifecycle behavior, select an execution profile, or add standing identity instructions.

A skill lives with the widest group that would use it. The framework's `skills/` holds procedures any installation would use. The instance's `skills/` holds the human's own procedures that apply across their projects; it may add a skill but never reuse a framework skill's name. A procedure that only makes sense inside one codebase lives in that project's repository at `.agents/skills/` and loads only for work there.

The immutable runtime assembles the framework and instance skills into one canonical directory and projects it into every agent workspace. Skills authored anywhere else, in an agent workspace or a harness's per-user folder, are unsupported: they create hidden policy and identity drift, and they exist on one machine only.

## Three source classes

Every loaded file comes from exactly one source class, framework, instance, or data, as [system-boundaries.md](docs/system-boundaries.md) defines them. The generated runtime assembles references and rendered copies from those sources. A harness-required filename points into the runtime bundle; it is not another authored copy.

## Why memory leaves Git

Memory and source code have different write models. Code and policy need review, coherent diffs, and deployment. Memory needs frequent fact capture, provenance, correction, compaction, selective access, and retention. Combining them makes ordinary learning dirty the software checkout and tempts unreviewed facts to become rules.

Memory evidence is append-only under `$HUMANWARE_DATA_ROOT/evidence/memory/events/`. Current memory is a mutable projection under `current/memory/`. A projection may merge or supersede facts because the evidence remains available. Harness-native memory stores are rebuildable caches over that projection.

## Rule promotion

An observation never silently becomes a rule.

1. Apply one-off feedback to the active task.
2. Record relevant evidence or a personal fact in the data plane; separate factual context from proposed procedure before updating current memory.
3. If the behavior should recur, locate its authoritative owner and implement the authorized correction there, replacing conflicting text rather than adding a parallel rule. Evidence capture alone does not complete a requested behavior change; completion follows the authorized outcome, with source-ready and runtime-active states distinguished.
4. Reusable behavior changes HumanwareOS through review.
5. Private approved behavior changes the instance through review.
6. Rebuild the runtime after merge; do not patch a generated prompt.

Spec edits replace existing text rather than appending a contradictory version. Git history carries rationale; active specs state current truth.

## Runtime assembly

The runtime builder receives a framework revision, instance revision, and data-root reference. It produces an immutable context bundle such as:

```text
runtime/<build-id>/
├── manifest.json
├── instructions/
│   ├── AGENTS.md
│   ├── specs/
│   └── agents/
├── config/
│   ├── instance.json
│   ├── runtime-profiles.json
│   ├── channel-adapters.json
│   └── domain-routes.json
└── adapters/
```

The runtime references current memory through the data service or instance-declared paths. It does not copy personal data into the build. Service definitions point at the stable `runtime/current` bundle; when a harness rejects instruction symlinks, the adapter materializes verified regular-file projections from that bundle and checks them for drift.

## Harness independence

OpenClaw, Pi, Cursor, Codex, and future harnesses read the same assembled identity and context contract. A harness may maintain its own session transcript or index, but that state is not authoritative. Switching harnesses creates a structured handoff and continues under the same identity, instance policy, and data scopes.

Permanent harness-specific instructions belong in a framework adapter or instance execution profile. They do not belong in a persona file or memory.

## Conflict handling

When context disagrees:

1. Identify the source class and authority layer of each statement.
2. Follow the higher authority for the active task.
3. Treat lower contradictory policy as a defect and propose removal at its source.
4. Treat lower contradictory facts as a memory correction event and rebuild the projection.
5. Rebuild and verify the runtime; do not reconcile generated files by hand.

The goal is not to make agents interpret more prose consistently. It is to ensure there is only one authored owner for each kind of truth.
