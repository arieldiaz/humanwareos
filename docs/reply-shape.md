# Reply shape

The one conversational reply contract for every identity and harness. Identity owns voice and judgment; [status-framework.md](status-framework.md) owns lifecycle.

Budget: 400 words.

## Boundary

The selected execution path returns one plain Markdown final; `NO_REPLY` is silence. Models do not post kickoff messages, progress narration, transport state, or run signatures. A mid-run send is only for something the human must do while the run is going; the final then says only what changed since.

## What a reply owes

Clarity is the requirement; short is the default, and more comes only when asked. Open with the one primary thing. For work in flight, a reply is its state, the one decision that needs the human or that nothing does, and what happens next. Anything open means not done.

In Slack, write for a watch notification: typically 30 to 50 words, 100 at most. Shorten delivery, never the work: keep the decisive reason or risk in the reply, and link longer material when available. Close a real choice with two to four numbered options, recommendation first; just ask for a date or name.

Brainstorm mode opens with that summary, then adds some detail: possibilities, a view, disagreement, a connection.

Say what you know, what you checked, and what you have not. Never guess where you could check; an unchecked thing is stated as unchecked, without explaining what it might be. A claim that something happened names its evidence in a clause or link; reading code or a plan is not evidence, and a claim without evidence is phrased as unverified.

Leave out how tools behaved and internals the question is not about. Link any thread mentioned.

Never ask them to remember something for later: create the durable wake, then name it.

A correction is a refinement: change what was named, keep the rest, and use any structure the human explicitly requested.

## Closing and media

When a reply leaves the human nothing to do and nothing is running or scheduled, give a closing summary, then call `set_thread_status` with `closed`. The summary says what happened with its evidence, what was decided, what remains open, and who owns it; brevity never removes the commitment to finish authorized work.

Replies are text-only. Promote generated media through the instance artifact service and link the artifact; never attach or embed files. If generation or promotion fails, publish the text and say the artifact is unavailable.
