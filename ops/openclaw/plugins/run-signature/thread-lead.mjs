import {slackRoute} from "./slack-route.mjs";

// One in-memory lead per Slack thread: the identity the human last @-named alone. Only the lead answers,
// so a message to one identity never wakes the other. A message naming several identities is answered by
// each of them once and leaves the lead as it was; naming nobody goes to the lead, or to the configured
// default when none is known. Only a typed @mention counts: Slack also reports "this bot already posted in
// the thread" as a mention, and that must not make the other identity a lead. Agent-authored messages are
// context, never triggers.
//
// Wired to before_dispatch, which the host runs for every inbound message and only for an account it is about
// to run (inbound_claim runs only for plugin-bound conversations, never for an ordinary Slack thread). That
// makes the accounts seen per thread the ones the host wakes there, and an account is silenced only when
// every identity chosen to answer is one of them or is @-named in this message: a thread only one identity
// is in, or a lead forgotten by a restart, never ends up with nobody answering.
//
// Mentions are read from event.body only. The host builds it from the Slack plugin's rawBody, the current
// message alone with each typed @ rendered as "<@UID> (Name)"; thread starter and history reach the prompt
// separately. event.content is the command text, with every <@UID> already stripped for every account.
export function registerThreadLead(api, {isExcludedChannel, botUserIds}) {
  const threads = new Map();
  api.on("before_dispatch", async (event, ctx) => {
    if (String(event.channel ?? ctx.channelId ?? "").toLowerCase() !== "slack" || event.isGroup === false) return;
    // The host passes no threadId here: a thread reply carries its root in the session key, a new thread's root is the message itself.
    const route = slackRoute({channel: ctx.conversationId, sessionKey: ctx.sessionKey}) ?? slackRoute({channel: ctx.conversationId, threadId: event.replyToId ?? event.messageId});
    const senderId = event.senderId ?? ctx.senderId;
    const accountId = String(ctx.accountId ?? ctx.sessionKey?.match(/^agent:([^:]+)/i)?.[1] ?? "").toLowerCase();
    if (!route || !senderId || !accountId || isExcludedChannel(route.channel)) return;
    const key = `${route.channel}:${route.threadId}`;
    const thread = threads.get(key) ?? threads.set(key, {lead: undefined, seen: new Set()}).get(key);
    thread.seen.add(accountId);  // before the first await, so the other account's concurrent call sees it
    const bots = await botUserIds();
    if ([...bots.values()].includes(senderId)) return {handled: true};
    const fallback = String(api.pluginConfig?.defaultSlackAccount ?? "").toLowerCase();
    if (!fallback) return;
    const named = [...bots].filter(([, id]) => new RegExp(`<@${id}(?:\\|[^>]*)?>`).test(event.body ?? "")).map(([account]) => account.toLowerCase());
    if (named.length === 1) thread.lead = named[0];
    const answering = named.length ? named : [thread.lead ?? fallback];
    if (!answering.includes(accountId) && answering.every(account => named.includes(account) || thread.seen.has(account))) return {handled: true};
  });
}
