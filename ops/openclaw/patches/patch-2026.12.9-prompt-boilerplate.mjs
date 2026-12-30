import fs from "node:fs";
import path from "node:path";
import {SUPPORTED_VERSION, resolveSlackPluginDist} from "./slack-plugin-root.mjs";

// Three per-turn prompt injections contradict the instance's layer-2 specs
// (docs/slack-style.md, docs/reply-shape.md) and win by proximity unless the
// specs spend words overriding them every turn:
//
//   1. The core group-chat context (buildGroupChatContext) tells the agent to
//      "mostly lurk" and reply when it "can add clear value", and to avoid
//      "document-style spacing". Unprompted speech is governed by the
//      operator's channel rules, an explicit mention always gets a response,
//      and reply structure is owned by docs/reply-shape.md.
//
//   2. The Slack plugin's inboundFormattingHints says OpenClaw converts
//      Markdown to mrkdwn and steers tabular data to presentation table
//      blocks. This instance renders Markdown into Block Kit rich_text via
//      patch-2026.12.9-slack-rich-text.mjs and wants small tables as fenced
//      text, so the hint states the house render chain instead.
//
//   3. The reply-delivery guidance (buildHarnessVisibleReplyGuidance) invites
//      a `final=false` send "for progress", in both its automatic-delivery
//      and message-tool-owned variants, so agents post twice in one turn.
//      docs/reply-shape.md allows a mid-run send only for something the human
//      must do while the run continues. Only that invitation is replaced; the
//      delivery mechanics around it are untouched.
//
// Plugin hooks cannot fix this: before_prompt_build never sees the assembled
// text, so surgical removal is impossible.
//
// Idempotent, fails closed if the bundle shape changed. Restart the gateway
// after applying.

const coreDist = process.env.OPENCLAW_CORE_DIST ?? path.join(process.env.OPENCLAW_PACKAGE_ROOT || "/opt/homebrew/lib/node_modules/openclaw", "dist");
const coreVersion = JSON.parse(fs.readFileSync(path.join(coreDist, "..", "package.json"), "utf8")).version;
if (coreVersion !== SUPPORTED_VERSION) throw new Error(`Unsupported OpenClaw core version ${coreVersion}; review the patch.`);
const slackBundles = path.join(resolveSlackPluginDist(), ".setup");

function patchOne(dir, contains, label, edit) {
  const files = fs.readdirSync(dir).filter((name) => name.endsWith(".mjs")).map((name) => path.join(dir, name)).filter((file) => fs.readFileSync(file, "utf8").includes(contains));
  if (files.length !== 1) throw new Error(`Expected one ${label} bundle in ${dir}, found ${files.length}; review the installed version.`);
  const source = fs.readFileSync(files[0], "utf8");
  const next = edit(source);
  if (next === source) return "already patched";
  fs.writeFileSync(files[0], next);
  return "patched";
}

const lurkBefore = "o.push(`Be a good group participant: mostly lurk and follow the conversation; reply only when directly addressed or you can add clear value. Emoji reactions are welcome when available.`);";
const lurkAfter = "o.push(`Reply when directly addressed. Whether to speak unprompted is governed by the operator's channel rules, not by your own judgment of added value. An explicit mention always gets a response. Emoji reactions are welcome when available.`);";
const humanPattern = /o\.push\(`Write like a human\.\$\{l\}[^`]*`\);/g;
const humanAfter = "o.push(`Follow the operator's reply-style rules for formatting and structure where they exist; otherwise write like a human with normal chat conventions.${l}`);";

const progressRewrites = [
  ["Use \\`message\\` with \\`final=false\\` for progress.", "Send with \\`message\\` and \\`final=false\\` only for something the human must do while this run continues; never for progress."],
  ["For progress, set \\`final=false\\`.", "Set \\`final=false\\` only for something the human must do while this run continues; never for progress."],
];

const hintsBefore = [
  "inboundFormattingHints: () => ({",
  '\t\t\ttext_markup: "markdown",',
  "\t\t\trules: [",
  '\t\t\t\t"Write replies in standard Markdown; OpenClaw converts them to Slack mrkdwn.",',
  '\t\t\t\t"Bold uses **double asterisks**; *single asterisks* or _underscores_ produce italics.",',
  '\t\t\t\t"Links use [label](url). Keep Slack mentions as <@USER_ID>.",',
  '\t\t\t\t"Use presentation table blocks for tabular data; Markdown pipe tables are not auto-promoted.",',
  '\t\t\t\t"Only raw Block Kit or presentation text fields use Slack mrkdwn directly: *bold*, _italic_, ~strike~, and <url|label> links. Avoid Markdown headings or pipe tables in those fields."',
  "\t\t\t]",
  "\t\t}),",
].join("\n");
const hintsAfter = [
  "inboundFormattingHints: () => ({",
  '\t\t\ttext_markup: "markdown",',
  "\t\t\trules: [",
  '\t\t\t\t"Write standard Markdown (**bold**, ## headings, - lists, [label](url)); the gateway renders it for Slack.",',
  '\t\t\t\t"Never hand-write Slack mrkdwn (*bold*, <url|label>).",',
  '\t\t\t\t"No pipe tables; tabular data goes in a fenced code block."',
  "\t\t\t]",
  "\t\t}),",
].join("\n");

const result = {
  core: patchOne(coreDist, "function buildGroupChatContext", "group-chat context", (source) => {
    if (source.includes(lurkAfter)) return source;
    if (source.split(lurkBefore).length !== 2 || (source.match(humanPattern) ?? []).length !== 1) throw new Error("Group-chat context lines changed; review the installed version.");
    return source.replace(lurkBefore, () => lurkAfter).replace(humanPattern, () => humanAfter);
  }),
  slack: patchOne(slackBundles, "inboundFormattingHints: () => ({", "Slack formatting-hints", (source) => {
    if (source.includes(hintsAfter)) return source;
    if (source.split(hintsBefore).length !== 2) throw new Error("inboundFormattingHints block has an unexpected shape; review the installed version.");
    return source.replace(hintsBefore, () => hintsAfter);
  }),
  delivery: patchOne(coreDist, "function buildHarnessVisibleReplyGuidance", "reply-delivery guidance", (source) => {
    if (progressRewrites.every(([, after]) => source.includes(after))) return source;
    if (progressRewrites.some(([before]) => source.split(before).length !== 2)) throw new Error("Reply-delivery progress lines changed; review the installed version.");
    return progressRewrites.reduce((text, [before, after]) => text.replace(before, () => after), source);
  }),
};
console.log(JSON.stringify(result));
