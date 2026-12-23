# Voice channel

The voice channel is a first-party adapter around ordinary OpenClaw agent sessions. It has two modes: conversational turns, where the client speaks and listens, and capture intake, where a recording or captured item becomes owner work in the Slack intake channel. Neither adds an agent, memory store, Slack mirror, or cloud speech.

Budget: 1,000 words.

## Conversational turns

The client performs speech recognition and playback and sends only the recognized text to a loopback service through the instance's private tailnet surface. The service authenticates the request, serializes turns onto one configured agent session, invokes OpenClaw without delivery elsewhere, and returns the visible reply plus bounded run metadata.

For an iPhone Shortcut, Apple Dictation supplies text and Speak Text renders the response. Raw audio does not reach HumanwareOS.

The instance selects the agent and provisions the bearer credential. The reference service is fixed to Liv and accepts only an authenticated owner request. The selected agent keeps its normal profile, context, tools, and permissions.

Voice may ask the agent to read or mutate Slack through a workspace tool backed by the instance's configured Slack account. The tool exists only for the configured voice session, offers channel discovery, thread reading, replies, and thread creation, and never exposes its credential. The agent reports only a tool's confirmed Slack result. The voice conversation stays on the voice surface, never mirrored into Slack.

The service binds to loopback behind the instance's private network boundary. Every turn requires a bearer credential held in the instance secret manager and on the owner's device. Headers disable caching and referrer propagation. Prompts use mode-`0600` temporary files outside source, deleted after invocation. Logs never record authorization headers or bodies. This mode stores no audio and creates no separate transcript; OpenClaw's canonical session and activity evidence remain authoritative.

## Capture intake

[services/voice-intake](services/voice-intake) turns one capture from an owner device into an owner request, as if the owner had typed it in a Slack thread. A capture is a recording, dictated text, a typed note, or a photo, PDF, or link with an optional note.

**Ingress and authority.** A client posts the capture with device name and model, capture time, and any coordinates and place, read afterwards so location never delays it. The generated owner Shortcut records immediately and sends its version; an outdated one is told, never refused. An app names itself instead and may name a context: one the instance maps starts that agent's turn; any other reaches the default agent, marked; `meal` and `journal` marks carry a procedure ([ops/meals](ops/meals/README.md)); `health` is the app's Apple Health document, imported by code ([ops/health](ops/health/IMPORTERS.md)): no post, no turn. An outside app's capture through the [MCP bridge](services/grok-mcp/README.md) has no owner authority: posted, no turn. Only an edge tunnel reaches the capture listener, opening no inbound port. The owner device's credential is the turn's authority, as aligned DKIM is for owner mail in [email-intake.md](email-intake.md): an edge-validated access service token or, inside the private-domain boundary, a [paired](services/voice-intake/README.md) key. Anyone there can pair; Slack announces each pairing. Captures record their credential, so a revoked one's captures can be found.

**Evidence.** The service reads the type from the bytes and rejects anything else; a link must be a web address. Near-silent or sub-half-second clips are refused unstored. The original is Tier 0 evidence, written create-only, mode `0600`, under the instance evidence root with a metadata record before the capture row exists, and never uploaded; sending an item supplies it to the admitted turn only. The capture id digests kind, device, capture time, content, and note, so a retry is the same capture, never a second turn.

**Mechanics.** A serial worker advances each capture row: local whisper.cpp transcription of a recording; the root post, titled with the first words of the transcript or note, else the item's name; the transcript reply; then admission of one agent turn. A `diagnostic` joins its device's thread for the local day. The optional loopback model then retitles the root and groups a long reply into titled topic paragraphs, in place, off the critical path: it only groups sentence numbers, and code assembles the original sentences, or plain paragraphs when grouping is incomplete. Transcription and posts are idempotent and retry within a bound, then hold. Each post carries Slack metadata naming its capture and part, so a lost response is found, not reposted. They post as the owner when the instance supplies an owner user token with only `chat:write`, else as the agent's bot, whose token always reads and verifies; edits use the posting token. The root never mentions the agent: admission starts the turn.

**Slack shape.** The root is only the title. The first reply opens with the device emoji, context and place label, a shared link, the transcript or note, a private-domain link to the original, and a closing rule. Coordinates stay in the ledger and evidence, never Slack. The agent's final reply lists the actions taken with links and names every task the owner stated and what was done with it.

**Dispatch.** The confirmed root determines the canonical Slack thread session key, so owner replies continue it. The turn is admitted through the gateway's `agent` method with protected credential resolution, explicit Slack account, channel, and thread, `deliver: true`, and a stable idempotency key. The message carries only a private request record's path, never the owner's words. The agent keeps its tools and approval boundaries. An unknown admission is reconciled from `agent.wait` on the stable run id or held, never re-executed.

**Originals.** A second loopback listener serves a stored recording, photo, or PDF by capture id under its recorded type, with byte ranges, only behind the private-domain boundary. Held rows make health fail. [video-sessions.md](docs/video-sessions.md) owns video sessions.

The instance supplies the ingress hostname and tunnel, private origin and routes, agent and any context map, Slack channel registry name, bot token, optional owner user token, time zone, whisper.cpp model file, and optional summarizer model.

## Root status

Root status stays human-controlled under `status-framework.md`; neither mode changes root status reactions.
