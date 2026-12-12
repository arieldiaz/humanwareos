import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {resolveSlackPluginDist} from "./slack-plugin-root.mjs";

// Slack's plain `text` field renders mrkdwn, which has no list primitive, and
// upstream 2026.12.9 still converts authored Markdown only to mrkdwn text:
// lists become literal "• " lines whose wrapped lines snap back to column 0,
// and headings have no block. Hanging indents, true ordered lists, quotes,
// code blocks, and heading blocks only exist in Block Kit `rich_text`/`header`
// on the `blocks` field.
//
// This patch installs an instance-owned markdown -> rich_text converter into
// the Slack plugin and wires it into the text chunk post of sendMessageSlack
// (send-*.mjs), which both agent reply payloads and the message tool reach
// for text without explicit blocks; explicit caller-provided blocks take the
// upstream blocks branch and are untouched.
//
// The mrkdwn chunk stays Slack's notification/fallback text, and the converter
// returns null (no behavior change) for plain prose, oversized messages, media,
// multi-chunk, literal, plain-text or pre-rendered mrkdwn sends, and anything
// over Slack's block limits.
//
// It also makes a channel root one line: a multi-line text send with no
// thread posts its first line as the root and the rest as the first reply in
// that thread, so the shape holds whichever harness or tool posted it. Media,
// block, literal, DM and threaded sends are untouched.
//
// Idempotent, fails closed if the bundle shape changed. Restart the gateway
// after applying.

const pluginRoot = path.join(resolveSlackPluginDist(), ".setup");
const moduleSource = path.join(path.dirname(fileURLToPath(import.meta.url)), "slack-rich-text/markdown-to-rich-text.mjs");
const MODULE_NAME = "openclaw-instance-rich-text.js";

if (!fs.existsSync(pluginRoot)) throw new Error(`Slack plugin bundles not found at ${pluginRoot}; the install layout changed and must be reviewed.`);
if (!fs.existsSync(moduleSource)) throw new Error(`Converter module missing at ${moduleSource}.`);

const matches = fs.readdirSync(pluginRoot)
  .filter((name) => /^send-.*\.mjs$/.test(name))
  .filter((name) => fs.readFileSync(path.join(pluginRoot, name), "utf8").includes("async function sendMessageSlack("));
if (matches.length !== 1) throw new Error(`Expected exactly one Slack send bundle in ${pluginRoot}, found ${matches.length}.`);
const sendFile = path.join(pluginRoot, matches[0]);

// Install the converter next to the bundle it is imported from.
fs.copyFileSync(moduleSource, path.join(pluginRoot, MODULE_NAME));

const chunkStart = "\t\t\t\tlet resolvedChunks;\n";
const chunkEnd = "\t\t\t\tconst mediaMaxBytes";
const steps = [
  [`\t\t\tlet lastMessageId = "";`, `\t\t\tlet lastMessageId = "";\n\t\t\tlet rootTs;`],
  [`\t\t\t\t\tthreadTs: opts.threadTs,\n\t\t\t\t\tidentity: sendIdentity,`, `\t\t\t\t\tthreadTs: opts.threadTs ?? rootTs,\n\t\t\t\t\tidentity: sendIdentity,`],
  [`\t\t\tlet messages;`, `\t\t\tlet messages;\n\t\t\tlet rootSplit;`],
  // The root title posts first; every chunking mode then chunks only the body.
  [chunkStart, `\t\t\t\trootSplit = !opts.threadTs && !opts.mediaUrl && !blocks && !opts.literalText && recipient.kind === "channel" ? splitSlackChannelRoot(trimmedMessage) : null;\n\t\t\t\tconst chunkSource = rootSplit ? rootSplit.body : trimmedMessage;\n${chunkStart}`],
  // Only a single-message, media-free Markdown send (or the body after a root title) gets blocks.
  [`\t\t\t\t} else chunksToPost = resolvedChunks.length ? resolvedChunks : [""];\n\t\t\t\tmessages = chunksToPost.map((text) => opts.textIsSlackPlainText ? {\n\t\t\t\t\ttext,\n\t\t\t\t\tmrkdwn: false\n\t\t\t\t} : { text });`,
    `\t\t\t\t} else chunksToPost = rootSplit ? [rootSplit.title, ...resolvedChunks] : resolvedChunks.length ? resolvedChunks : [""];\n\t\t\t\tmessages = chunksToPost.map((text, partIndex) => {\n\t\t\t\t\tconst autoRichTextBlocks = chunksToPost.length === (rootSplit ? 2 : 1) && partIndex === chunksToPost.length - 1 && !opts.mediaUrl && !opts.textIsSlackPlainText && !opts.textIsSlackMrkdwn && !opts.literalText ? markdownToSlackRichTextBlocks(rootSplit ? rootSplit.body : trimmedMessage) : void 0;\n\t\t\t\t\treturn opts.textIsSlackPlainText ? { text, mrkdwn: false } : {\n\t\t\t\t\t\ttext,\n\t\t\t\t\t\t...autoRichTextBlocks?.length ? { blocks: autoRichTextBlocks } : {}\n\t\t\t\t\t};\n\t\t\t\t});`],
  [`\t\t\t\tif (pendingBlockFallback && partDelivery.meta?.slackQuestionActionIds.length) questionDelivery = partDelivery;`, `\t\t\t\tif (rootSplit && partIndex === 0) rootTs = partDelivery.messageId;\n\t\t\t\tif (pendingBlockFallback && partDelivery.meta?.slackQuestionActionIds.length) questionDelivery = partDelivery;`],
  [`\t\t\t\tmessageId: lastMessageId,\n\t\t\t\tchannelId: deliveredChannelId,`, `\t\t\t\tmessageId: rootTs ?? lastMessageId,\n\t\t\t\tchannelId: deliveredChannelId,`],
];

let source = fs.readFileSync(sendFile, "utf8");
let send = "alreadyPatched";
if (!source.includes("splitSlackChannelRoot")) {
  for (const [before] of steps) {
    if (source.split(before).length !== 2) throw new Error(`sendMessageSlack shape changed in ${sendFile}; review before patching.`);
  }
  const start = source.indexOf(chunkStart);
  const end = source.indexOf(chunkEnd, start);
  const chunking = source.slice(start, end);
  if (end === -1 || chunking.split("trimmedMessage").length !== 8) throw new Error(`sendMessageSlack chunking changed in ${sendFile}; review before patching.`);
  source = source.slice(0, start) + chunking.replaceAll("trimmedMessage", "chunkSource") + source.slice(end);
  for (const [before, after] of steps) source = source.replace(before, () => after);
  source = `import { markdownToSlackRichTextBlocks, splitSlackChannelRoot } from "./${MODULE_NAME}";\n${source}`;
  fs.writeFileSync(sendFile, source);
  send = "patched";
}

console.log(JSON.stringify({ module: MODULE_NAME, send }));
