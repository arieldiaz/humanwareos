import {slackRoute} from "./slack-route.mjs";

// One in-memory lead per Slack thread: the identity the human last @-named alone. Only the lead answers,
// so a message to one identity never wakes the other. A message naming several identities is answered by
// each of them once and leaves the lead as it was; naming nobody goes to the lead, or to the configured
// default when none is known. Only a typed @mention counts: Slack also reports "this bot already posted in
// the thread" as a mention, and that must not make the other identity a lead. Agent-authored messages are
// context, never triggers.
export function registerThreadLead(api, {isExcludedChannel, botUserIds}) {
  const leads = new Map();
  api.on("inbound_claim", async (event, ctx) => {
    if (String(event.channel ?? ctx.channelId ?? "").toLowerCase() !== "slack" || event.isGroup === false) return;
    const route = slackRoute({channel: event.conversationId ?? ctx.conversationId, threadId: event.threadId ?? event.replyToId ?? ctx.threadId ?? event.messageId});
    const senderId = event.senderId ?? ctx.senderId;
    if (!route || !senderId || isExcludedChannel(route.channel)) return;
    const bots = await botUserIds();
    if ([...bots.values()].includes(senderId)) return {handled: true};
    const fallback = String(api.pluginConfig?.defaultSlackAccount ?? "").toLowerCase();
    if (!fallback) return;
    const accountId = String(event.accountId ?? ctx.accountId ?? ctx.sessionKey?.match(/^agent:([^:]+)/i)?.[1] ?? "").toLowerCase();
    const text = [event.content, event.body, event.bodyForAgent].join("\n");
    const named = [...bots].filter(([, id]) => new RegExp(`<@${id}(?:\\|[^>]*)?>`).test(text)).map(([account]) => account.toLowerCase());
    const key = `${route.channel}:${route.threadId}`;
    if (named.length === 1) leads.set(key, named[0]);
    const answering = named.length ? named : [leads.get(key) ?? fallback];
    if (!answering.includes(accountId)) return {handled: true};
  });
}
