#!/usr/bin/env node
// A scheduled job's run has no Slack thread of its own, so the gateway does not offer it the status tool.
// This queues the same command for the root that run posted; the projector stays the only writer of the reaction.
import {pathToFileURL} from "node:url";
import {STATUS, queueThreadStatus} from "../openclaw/plugins/run-signature/status-command.mjs";
import {slackRoute} from "../openclaw/plugins/run-signature/slack-route.mjs";

export async function queueRootStatus([dataRoot, channel, rootTs, status, agent], dependencies) {
  const route = slackRoute({channel, threadId: rootTs});
  if (!dataRoot || !route || !(status in STATUS) || !agent)
    throw new Error("usage: slack-root-status.mjs <data-root> <channel-id> <root-ts> <working|act|scheduled|waiting|closed|unknown> <agent>");
  await queueThreadStatus(dataRoot, {route, status, requestedBy: agent, id: `slack:${route.channel}:${route.threadId}:root:${status}`}, dependencies);
  return `Queued root status for ${route.channel} ${route.threadId}: ${status}.`;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  try { console.log(await queueRootStatus(process.argv.slice(2))); }
  catch (error) { console.error(String(error?.message ?? error)); process.exit(2); }
}
