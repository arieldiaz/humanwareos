import {randomUUID} from "node:crypto";
import {appendFile, mkdir} from "node:fs/promises";
import {dirname, join} from "node:path";
import {slackRoute} from "./slack-route.mjs";

export const STATUS = {
  working: "🔄 Working",
  act: "✋ Act",
  scheduled: "🗓️ Scheduled",
  waiting: "🚧 Waiting",
  closed: "✅ Closed",
  unknown: null,
};
const reply = (text, isError) => ({content: [{type: "text", text}], ...(isError ? {isError} : {})});

// Every bot-owned root status goes through this journal. The projector is the only writer of the reaction,
// so the ownership rules live in one place. `when` (a status or a list) makes the write conditional on the status the bot holds;
// `hold` marks a status the owner asked for, which the projector keeps until the thread's next run.
export async function queueThreadStatus(dataRoot, {route, status, requestedBy, id, when, hold}, {append = appendFile, makeDir = mkdir} = {}) {
  const filePath = join(dataRoot, "operations", "slack-notion-sync", "commands.jsonl");
  await makeDir(dirname(filePath), {recursive: true, mode: 0o700});
  await append(filePath, `${JSON.stringify({
    schemaVersion: 1,
    id: `status-command:${id}`,
    observedAt: new Date().toISOString(),
    channelId: route.channel,
    messageTs: route.threadId,
    status: STATUS[status],
    ...(when ? {when: Array.isArray(when) ? when.map(name => STATUS[name]) : STATUS[when]} : {}),
    ...(hold ? {hold: true} : {}),
    requestedBy,
  })}\n`, {mode: 0o600});
}

export function setThreadStatusTool(context, {dataRoot, append, makeDir, id = randomUUID}) {
  if (context.messageChannel !== "slack" || !context.sessionKey || !dataRoot) return;
  const route = slackRoute({
    channel: context.nativeChannelId,
    threadId: context.deliveryContext?.threadId,
    sessionKey: context.sessionKey,
    origin: context.deliveryContext,
  });
  if (!route) return;
  return {
    name: "set_thread_status",
    description: "Set or clear this Slack root's bot-owned workflow status when the owner asks for one the run would not set itself. Use working, act, scheduled, waiting, closed, or unknown. The status holds until the next run in this thread.",
    parameters: {
      type: "object",
      additionalProperties: false,
      required: ["status"],
      properties: {status: {type: "string", enum: Object.keys(STATUS)}},
    },
    async execute(_toolCallId, params) {
      try {
        context.assertInvocationCurrent?.();
        if (!(params?.status in STATUS)) throw new Error("invalid status");
        await queueThreadStatus(dataRoot, {
          route, status: params.status, id: id(), hold: true,
          requestedBy: context.agentAccountId ?? (String(context.agentId ?? "").toLowerCase() || null),
        }, {append, makeDir});
      } catch (error) {
        return reply(String(error?.message ?? error), true);
      }
      return reply(`Queued bot-owned thread status: ${params.status}.`);
    },
  };
}
