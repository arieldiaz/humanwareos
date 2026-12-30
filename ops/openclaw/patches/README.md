# OpenClaw instance patches

Runtime activation must run `scripts/apply-openclaw-patches.sh` after stopping the gateway and before starting it again. Patch file names carry the one OpenClaw version they are written for, and `SUPPORTED_VERSION` in `slack-plugin-root.mjs` names the same release for the patches' own checks. The runner refuses any other installed version, a mixed or empty set, applies every production `patch-<version>-*.mjs` file in stable order, and stops on the first failure. Changing a patch file without running the runner leaves the installed OpenClaw bundles stale even when the immutable Humanware runtime revision advances.

These are narrow, version-scoped patches for the globally installed OpenClaw runtime and its Slack plugin. Each is idempotent, fails closed when an anchor or version does not match, and requires a gateway restart. Each exists only until upstream fixes the behavior; on every upgrade, re-check each patch against stock and delete what upstream fixed.

Instance-owned declarative configuration lives one level up:

- `agents.patch.json5` — agent identities, defaults, and model selection.
- `models.patch.json5` — model aliases and default fallbacks.
- `runtime.patch.json5` — local media preprocessing and ACP harness policy.

## Upgrade and activation

Patches are applied by `scripts/openclaw-runtime.sh activate`, after the staged package is installed and before the gateway starts. Changing the pinned OpenClaw version means staging that version, re-checking every patch anchor against its stock text, and deleting what upstream fixed. There is no manual recipe; Doctor is not part of activation.

`slack-plugin-root.mjs` selects the single installed Slack plugin generation of that version and fails closed if discovery is ambiguous; set `OPENCLAW_SLACK_PLUGIN_ROOT` to choose one explicitly.

Each patch test runs against the published stock packages, never a fixture written to match an anchor: `stock-openclaw.mjs` fetches them once from npm, or uses the extracted copy named by `HUMANWARE_OPENCLAW_STOCK`, as CI does.

## Core reliability

`patch-2026.12.9-cli-commentary-projection.mjs` keeps CLI pre-tool narration out of the final channel reply when the surface has no live-commentary listener. Stock classifies text before a tool call as commentary only when a listener exists, and Slack supplies one only with progress streaming on; with streaming off the final reply is the narration plus the answer. The patch makes classification independent of observation: a listener receives commentary when present, otherwise it is discarded. Stock 2026.12.9 takes a single message's text from the CLI result, so the former block-boundary rewrite was removed.

`patch-2026.12.9-ingress-redaction.mjs` redacts credential-shaped fields (`token`, `authorization`, `cookie`, `x-slack-signature`) from persisted channel ingress payloads and from `openclaw channels dead-letters --json` output; stock still stores the raw Slack Events API body. OpenClaw 2026.12.9 retired the restart-recovery run fence (`restartRecoveryRuns` survives only as a Doctor legacy key), so the former current-writer terminal fix was removed.

`patch-2026.12.9-slack-human-status-events.mjs` offers structured Slack reaction events to the Humanware status bridge before stock reaction notifications render them as prose. A claimed configured-human canonical status event is journaled for the Notion projector and silently consumed, so it neither starts a model turn nor posts text. Nonclaimed events retain stock behavior; the instance disables general reaction notifications.

`../plugins/run-signature/slack-spin-out.mjs` posts the brief as one ordinary top-level message through stock send, then owns scaffold cleanup, status and durable session creation with high reasoning set before the initial run; the session replies in that message's thread.

## Prompt boilerplate

`patch-2026.12.9-prompt-boilerplate.mjs` rewrites three per-turn prompt injections that contradict the instance's layer-2 specs and win by proximity:

- the core group-chat context in `buildGroupChatContext`: "mostly lurk … add clear value" becomes an explicit rule (unprompted speech is governed by the operator's channel rules; an explicit mention always gets a response), and "not document-style spacing" is removed because reply structure is owned by `docs/reply-shape.md`;
- the Slack plugin's `response_format` hint, which says Markdown is converted to Slack mrkdwn and requires presentation table blocks, while this instance renders Markdown as rich_text blocks and `docs/slack-style.md` uses fenced text for small tables;
- the reply-delivery guidance in `buildHarnessVisibleReplyGuidance`, which invites a `final=false` send "for progress" in both its automatic-delivery and message-tool-owned variants, so agents post twice in one turn; it becomes "only for something the human must do while this run continues; never for progress", as `docs/reply-shape.md` requires, with the delivery mechanics around it unchanged.

Plugin hooks cannot do this: `before_prompt_build` never sees the assembled text, so surgical removal is impossible.

## Slack rich_text rendering

`patch-2026.12.9-slack-rich-text.mjs` gives Slack replies real Block Kit structure. Stock 2026.12.9 still converts authored Markdown to mrkdwn text unless callers provide explicit blocks; Slack's `text` field has no list primitive, so wrapped lines lose hanging indents and nested items get no real depth. Hanging indents, true ordered lists, quote and code primitives, and heading blocks exist only in `rich_text`/`header` blocks.

The same patch makes a channel root one brief line: a text send with no thread posts its first line at the root, narrowed to a leading bold title or, past 120 characters, its first sentence, and the rest as the first reply in that thread, and the send result names the root. A long line with no sentence end in its first 120 characters keeps its leading clause, or its opening words and an ellipsis, at the root and goes whole into the reply, so no root is a paragraph. Media, block, literal, DM and threaded sends are untouched. This is the one place every harness and tool reaches, so the shape no longer depends on the model choosing the work-thread tool.

The converter lives in `slack-rich-text/markdown-to-rich-text.mjs` (unit tests alongside it). It is copied into the Slack plugin dist as `openclaw-instance-rich-text.js` and wired into the chunk post in `send-*.mjs`, which both agent replies and the message tool reach. Explicit caller-supplied blocks always win, and text flagged as Slack plain text or mrkdwn is left alone. The mrkdwn string stays as Slack's notification/fallback `text`. The converter returns `null`, leaving stock behavior, for plain prose with no list/heading/quote/code structure, multi-chunk, literal or media sends, input over 10k characters, and anything over 45 blocks. Streaming is off in this instance; if enabled, streamed replies would use stock mrkdwn.

Slack has one heading size (`header`), so `#`/`##` become `header` blocks and `###`+ become bold rich_text lines. `rich_text` text is raw, not mrkdwn, so HTML entities are unescaped, `:emoji:` shortcodes become `emoji` elements, and user/channel mentions become `user`/`channel` elements.
