import fs from "node:fs";
import path from "node:path";
import {resolveSlackPluginDist} from "./slack-plugin-root.mjs";

// A turn started outside Slack can leave a routing key as displayName. After
// ingress it can instead be a channel slug. Neither names the thread. Only
// use the bot's own root here; other authors retain stock context filtering.
function threadDisplayName(name, roomReply, starter, ctx) {
  if (!roomReply || !/^slack:(?:channel:[a-z0-9]+:thread:\d+\.\d+|g-[cg][a-z0-9]+|[^:#]*#[^:\s]+)$/i.test(name)) return name;
  if (starter?.text && isSlackThreadAuthorCurrentBot({
    identity: {botUserId: ctx.botUserId, botId: ctx.botId}, author: starter,
  })) {
    // Slack rejects semicolons in session names, including entity delimiters.
    return starter.text.replaceAll("&lt;", "<").replaceAll("&gt;", ">").replaceAll("&amp;", "&")
      .replaceAll(";", ",").replace(/\s+/g, " ").trim() || undefined;
  }
  return undefined; // stock falls back to the visibility-filtered ThreadLabel
}

const dir = path.join(resolveSlackPluginDist(), ".setup");
const files = fs.readdirSync(dir).filter(name => /^pipeline\.runtime-.*\.mjs$/.test(name));
if (files.length !== 1) throw new Error("Expected one Slack pipeline bundle");
const file = path.join(dir, files[0]);
const source = fs.readFileSync(file, "utf8");
const before = "sessionDisplayName: sessionEntry?.displayName,";
const after = "sessionDisplayName: (" + threadDisplayName.toString() + ")(sessionEntry?.displayName, isRoomish && isThreadReply, threadStarter, ctx),";
const count = text => source.split(text).length - 1;
if (count(before) + count(after) !== 1 || !source.includes("title: prepared.sessionDisplayName ?? prepared.ctxPayload.ThreadLabel,") ||
    !source.includes("const threadStarter = await getThreadStarter();") || !source.includes("isSlackThreadAuthorCurrentBot({")) {
  throw new Error("Unexpected Slack thread title pipeline");
}
if (count(before)) fs.writeFileSync(file, source.replace(before, () => after));
console.log(JSON.stringify({slackThreadTitle: count(before) ? "patched" : "already patched"}));
