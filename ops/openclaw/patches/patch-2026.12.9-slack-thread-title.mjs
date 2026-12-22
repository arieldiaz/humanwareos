import fs from "node:fs";
import path from "node:path";
import {resolveSlackPluginDist} from "./slack-plugin-root.mjs";

// A room thread's title is its first post. Stock instead sends the session's display name, which core
// rewrites to a room slug every turn, or a "Slack thread #room: ..." label. An unreadable root sends no title.
function slackRootTitle(text) {
  // Mentions carry ids, not names; links show their label. Slack rejects semicolons in session names.
  return (text ?? "").replace(/<([^<>|]+)(?:\|([^<>]*))?>/g, (_, target, label) => label || (/^[@#!]/.test(target) ? "" : target))
    .replace(/\*([^*\n]+)\*/g, "$1").replaceAll("&lt;", "<").replaceAll("&gt;", ">").replaceAll("&amp;", "&")
    .replaceAll(";", ",").replace(/\s+/g, " ").trim() || undefined;
}

const dir = path.join(resolveSlackPluginDist(), ".setup");
const files = fs.readdirSync(dir).filter((name) => /^pipeline\.runtime-.*\.mjs$/.test(name));
if (files.length !== 1) throw new Error(`Expected one Slack pipeline bundle, found ${files.length}`);
const file = path.join(dir, files[0]);
let source = fs.readFileSync(file, "utf8");
const edits = [
  ["sessionDisplayName: sessionEntry?.displayName,",
    `sessionDisplayName: isRoomish ? (${slackRootTitle})(isThreadReply ? threadStarter?.text : message.text) : sessionEntry?.displayName,`],
  ["title: prepared.sessionDisplayName ?? prepared.ctxPayload.ThreadLabel,",
    "title: prepared.sessionDisplayName ?? (prepared.isRoomish ? undefined : prepared.ctxPayload.ThreadLabel),"],
];
const count = (text) => source.split(text).length - 1;
const patched = edits.every(([before, after]) => count(before) === 0 && count(after) === 1);
if (!patched) {
  for (const [before] of edits) if (count(before) !== 1) throw new Error(`Expected one Slack thread title anchor, found ${count(before)}: ${before}`);
  for (const [before, after] of edits) source = source.replace(before, () => after);
  fs.writeFileSync(file, source);
}
console.log(JSON.stringify({slackThreadTitle: patched ? "already patched" : "patched"}));
