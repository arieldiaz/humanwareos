import {slackRoute} from "./slack-route.mjs";

// One in-memory set of leads per Slack thread: the identities the human last @-named. Only the leads
// answer, so a message to one identity never wakes the other. Naming several makes every one of them
// a lead; a message that names nobody goes to the current leads, or to the configured default when none
// is known. Only a typed @mention counts: Slack also reports "this bot already posted in the thread" as a
// mention, and that must not make the other identity a lead. Agent-authored messages are context, never triggers.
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
    const current = named.length ? named : leads.get(key) ?? [fallback];
    leads.set(key, current);
    if (!current.includes(accountId)) return {handled: true};
  });
}
