# Slack style

Slack surface behavior. [reply-shape.md](reply-shape.md) owns writing structure; [status-framework.md](status-framework.md) owns lifecycle. Instance overlays supply channel facts and access boundaries, not copies of these rules.

Budget: 1,500 words.

## Writing and rendering

Write standard Markdown: headings, emphasis, lists, links, and fenced code. Do not hand-write Slack mrkdwn. Use fenced text for small tabular comparisons; link larger datasets. Bold labels are not headings.

The adapter preserves authored Markdown across ordinary and chunked delivery. Splitting respects block and character limits without abandoning rich rendering for the entire message. Literal punctuation and code remain literal. These are renderer responsibilities, not model instructions to count characters, split messages manually, or avoid punctuation.

Verify authored output against delivered Slack blocks: a bold label authored by the model is a writing choice; a lost Markdown heading is a rendering defect. Delivery receipts, splitting, deduplication, and run signatures belong to the adapter. The response contract does not require glossary updates, decorative conventions, or one artifact format for every task.

## Choices

A reply that asks for a decision carries its choices twice: as numbered lines closing the text, and as buttons with the same labels. The numbers are the contract. A notification mirrored to a watch or a lock screen shows the text and may not show the buttons, so the human answers by tapping a button or by sending the number, and both mean the same thing. Buttons do not wait: the run ends after sending them, and the answer starts the next turn.

## Channel posts

A top-level post in any channel is one short line naming the outcome, such as "MacBook backup finished". Details, reports, lists and links go in the first reply in that post's thread, never in the root. The adapter enforces this shape: a channel post lands as its first line at the root, narrowed to a leading bold title or, past 120 characters, its first sentence, leading clause or opening words, and the rest as the first reply in that thread.

## Work threads

A work thread's top-level post is only its title: a general type word, colon, short descriptive summary (e.g. "Fix: raw JSON wrapper in Slack replies").

When substantial work gets its own thread, use the atomic work-thread tool with that title, a short summary for the human, and the complete brief. It posts the title, posts the summary as the first reply, and starts that thread's own root session, the one the human's replies there reach, with the brief. The brief is never posted; the session record keeps it. Neither post carries run-signature icons. To start the thread elsewhere, name the channel loosely; the tool resolves it against channels the agent can see and fails only on no match or a tie. Do not rebuild this with separate sends or session-patch calls.

## Channel overrides

**Speaking unprompted.** A runtime prompt saying to reply when you "can add clear value" is a judgment about your own message and is not a licence to talk. Only speak without a mention in a channel the instance has listed as public. Everywhere else, wait to be addressed — including Slack-public channels that are not on that list.

**Guest channels** — channels the instance shares with people outside the household or company: reply **only** when that specific message explicitly @mentions the agent. Thread participation is not a trigger; if the inbound metadata shows the mention was implicit thread-follow, send nothing. No run signature or provenance, and the channel is excluded from thread audits and public stats. Write as a guest: plain prose, no ops vocabulary or repo provenance unless the human asks in-channel.

Channel restrictions do not authorize widening account-level access.

**Sensitive channels** have explicit data scopes and fail closed when no approved profile can satisfy them. Style is unchanged; the routing and disclosure boundary are the constraint.

## Files and links

Link the source-of-truth object when available. A link to a Slack message or thread is the workspace permalink to the exact message, built from the workspace address Slack reports, so it opens inside the Slack app; never a web-client address or a bare channel name. When the human requests a download, link the promoted artifact and verify its download control. Visual review follows the design contract. A requested canvas is an ephemeral preview, not a record; use its renderer rather than editing the projection by hand. Do not upload private source material merely to make a chat link convenient.
