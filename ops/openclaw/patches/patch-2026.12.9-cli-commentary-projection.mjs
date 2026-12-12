import fs from "node:fs";
import path from "node:path";
import {SUPPORTED_VERSION} from "./slack-plugin-root.mjs";

// Stock classifies CLI text before a tool call as commentary only when a live listener exists;
// without one (Slack with streaming off) the narration stays in the final reply. Classify it
// regardless: a listener still receives it, and otherwise it is discarded.

const packageRoot = process.env.OPENCLAW_PACKAGE_ROOT || "/opt/homebrew/lib/node_modules/openclaw";
const distDir = process.env.OPENCLAW_CORE_DIST || path.join(packageRoot, "dist");
const installedVersion = JSON.parse(fs.readFileSync(path.join(distDir, "..", "package.json"), "utf8")).version;
if (installedVersion !== SUPPORTED_VERSION) throw new Error(`OpenClaw ${installedVersion} is not ${SUPPORTED_VERSION}; review the CLI commentary patch before applying.`);

const before = "const F=Boolean(e.onCommentaryText)&&supportsCliJsonlToolEvents(e);";
const after = "const F=/*humanware:project-cli-pretool-commentary*/supportsCliJsonlToolEvents(e);";

const files = fs.readdirSync(distDir).filter((name) => /^cli-live-session-registry-.*\.mjs$/.test(name)).map((name) => path.join(distDir, name));
const result = {patched: 0, alreadyPatched: 0};
for (const file of files) {
  const source = fs.readFileSync(file, "utf8");
  if (source.includes(after)) result.alreadyPatched += 1;
  else if (source.split(before).length === 2) {
    fs.writeFileSync(file, source.replace(before, after));
    result.patched += 1;
  }
}
if (result.patched + result.alreadyPatched !== 1) throw new Error(`Expected one OpenClaw CLI commentary parser, found ${result.patched + result.alreadyPatched}; the installed version changed and must be reviewed.`);
console.log(JSON.stringify(result));
