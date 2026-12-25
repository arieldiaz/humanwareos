import {slackRoute} from "./slack-route.mjs";
import {MODE_REACTIONS} from "./human-status-events.mjs";

// A thread's mode, execution (⚡ zap) or brainstorm (🧠 brain), is read from the root's reactions and is independent
// of its status. A configured human's mode reaction wins; the bot-owned default is execution. Two different human
// modes are ambiguous and read as unknown, never resolved by order.
const MODES = {zap: "execution", brain: "brainstorm"};
const SLACK_READ_TIMEOUT_MS = 4_000;

export function humanThreadMode(reactions, humanActors) {
  const held = new Set();
  for (const reaction of reactions ?? []) {
    if (MODE_REACTIONS.has(reaction.name) && (reaction.users ?? []).some(user => humanActors.has(user))) held.add(reaction.name);
  }
  return held.size > 1 ? "ambiguous" : held.size === 1 ? MODES[[...held][0]] : undefined;
}

export function threadModeLine(root, humanActors) {
  const human = humanThreadMode(root?.reactions, humanActors);
  if (human === "ambiguous") return;
  return human ? `Thread mode: ${human} (set by the human on the root post)` : "Thread mode: execution (default)";
}

// Every agent turn in a Slack thread is told the mode. A Slack failure, a missing root, or a timeout says nothing:
// the turn never fails and the mode is never guessed.
export function registerThreadMode(api, {isExcludedChannel, readRoot, timeoutMs = SLACK_READ_TIMEOUT_MS}) {
  api.on("before_prompt_build", async (_event, ctx) => {
    const route = slackRoute({sessionKey: ctx?.sessionKey});
    if (!route || isExcludedChannel(route.channel)) return;
    const accountId = String(ctx.accountId ?? ctx.sessionKey.match(/^agent:([^:]+)/i)?.[1] ?? "").toLowerCase();
    const humanActors = new Set(api.pluginConfig?.humanStatusActors ?? []);
    let timer;
    try {
      const root = await Promise.race([
        readRoot(route, accountId),
        new Promise((_, reject) => { timer = setTimeout(() => reject(new Error("timed out")), timeoutMs); }),
      ]);
      const line = root ? threadModeLine(root, humanActors) : undefined;
      return line ? {appendContext: line} : undefined;
    } catch {
      return;
    } finally {
      clearTimeout(timer);
    }
  });
}
