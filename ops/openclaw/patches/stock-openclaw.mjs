import {execFileSync} from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {pathToFileURL} from "node:url";
import {SUPPORTED_VERSION} from "./slack-plugin-root.mjs";

// Patch tests run against the published stock packages, never a fixture written to match an
// anchor. HUMANWARE_OPENCLAW_STOCK names an extracted copy (`core/` and `slack/`); otherwise the
// copy is fetched once from npm into a shared cache.
const PACKAGES = {core: "openclaw", slack: "@openclaw/slack"};

export function stockRoot(env = process.env) {
  const root = env.HUMANWARE_OPENCLAW_STOCK || path.join(os.tmpdir(), `humanware-openclaw-stock-${SUPPORTED_VERSION}`);
  if (!fs.existsSync(root)) {
    const staging = fs.mkdtempSync(`${root}.partial-`);
    for (const [name, spec] of Object.entries(PACKAGES)) {
      const tarball = execFileSync("npm", ["pack", `${spec}@${SUPPORTED_VERSION}`, "--silent", "--pack-destination", staging], {encoding: "utf8"}).trim().split("\n").at(-1);
      fs.mkdirSync(path.join(staging, name));
      execFileSync("tar", ["-xzf", path.join(staging, tarball), "-C", path.join(staging, name), "--strip-components", "1", "package/package.json", "package/dist"]);
      fs.rmSync(path.join(staging, tarball));
    }
    try {
      fs.renameSync(staging, root);
    } catch (error) {
      fs.rmSync(staging, {recursive: true, force: true});
      if (!fs.existsSync(root)) throw error;
    }
  }
  for (const name of Object.keys(PACKAGES)) {
    const version = JSON.parse(fs.readFileSync(path.join(root, name, "package.json"), "utf8")).version;
    if (version !== SUPPORTED_VERSION) throw new Error(`Stock ${name} at ${root} is ${version}, not ${SUPPORTED_VERSION}`);
  }
  return root;
}

// A scratch copy holding the stock bundles whose names match `core` and `slack` (patterns tested
// against dist file names and Slack dist/.setup file names), and the environment that points the
// patches at it.
export function stockCopy(t, {core = [], slack = []}) {
  const stock = stockRoot();
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "humanware-openclaw-patch-"));
  t.after(() => fs.rmSync(root, {recursive: true, force: true}));
  const copy = (name, sub, patterns) => {
    fs.mkdirSync(path.join(root, name, sub), {recursive: true});
    fs.copyFileSync(path.join(stock, name, "package.json"), path.join(root, name, "package.json"));
    for (const file of fs.readdirSync(path.join(stock, name, sub)).filter((file) => patterns.some((pattern) => pattern.test(file)))) {
      fs.copyFileSync(path.join(stock, name, sub, file), path.join(root, name, sub, file));
    }
    return path.join(root, name, sub);
  };
  const env = {...process.env, OPENCLAW_PACKAGE_ROOT: path.join(root, "core"), OPENCLAW_CORE_DIST: copy("core", "dist", core), OPENCLAW_SLACK_PLUGIN_ROOT: path.join(root, "slack")};
  delete env.OPENCLAW_SLACK_DIST;
  return {env, core: env.OPENCLAW_CORE_DIST, slack: copy("slack", "dist/.setup", slack), stock};
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) console.log(stockRoot());
