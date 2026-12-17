// Lists the app conversations that changed since a time and have gone quiet. Plain code, read-only.
//   node pending.mjs --data-root <dir> [--since <ISO time>] [--quiet-seconds <n>]
// Prints {pending: [{session, source, startedAt, updatedAt, lines}], newest}. `newest` is the latest
// updatedAt returned (null when nothing is), for the caller to pass as the next --since.
import { realpathSync } from "node:fs";
import { readFile, readdir } from "node:fs/promises";
import { join } from "node:path";
import { parseArgs } from "node:util";
import { fileURLToPath } from "node:url";

async function listDirectory(path) {
  try {
    return await readdir(path);
  } catch (error) {
    if (error.code === "ENOENT") return [];
    throw error;
  }
}

async function readJson(path) {
  try {
    return JSON.parse(await readFile(path, "utf8"));
  } catch (error) {
    if (error.code === "ENOENT" || error instanceof SyntaxError) return null;
    throw error;
  }
}

export async function pendingSessions({ dataRoot, since = "1970-01-01T00:00:00Z", quietSeconds = 0, now = new Date() }) {
  const after = Date.parse(since);
  if (Number.isNaN(after)) throw new Error("--since must be an ISO-8601 time");
  if (!Number.isFinite(quietSeconds) || quietSeconds < 0) throw new Error("--quiet-seconds must be a number of seconds, 0 or more");
  const sessions = join(dataRoot, "evidence", "sessions");
  const pending = [];
  for (const year of (await listDirectory(sessions)).filter((name) => /^\d{4}$/.test(name)).sort()) {
    for (const month of (await listDirectory(join(sessions, year))).filter((name) => /^\d{2}$/.test(name)).sort()) {
      for (const name of (await listDirectory(join(sessions, year, month))).sort()) {
        const folder = join(sessions, year, month, name);
        const session = await readJson(join(folder, "session.json"));
        if (session?.origin !== "connect") continue;
        const updated = Date.parse(session.updatedAt);
        if (Number.isNaN(updated) || updated <= after || now.getTime() - updated < quietSeconds * 1000) continue;
        const transcript = await readFile(join(folder, "transcript.jsonl"), "utf8").catch((error) => {
          if (error.code === "ENOENT") return "";
          throw error;
        });
        pending.push({
          session: `data:evidence/sessions/${year}/${month}/${name}`,
          source: session.source,
          startedAt: session.startedAt,
          updatedAt: session.updatedAt,
          lines: transcript.split("\n").filter(Boolean).length,
        });
      }
    }
  }
  pending.sort((a, b) => Date.parse(a.updatedAt) - Date.parse(b.updatedAt));
  return { pending, newest: pending.at(-1)?.updatedAt ?? null };
}

// The runtime starts this through a symlinked `current`, and Node gives the module its real path.
if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const { values } = parseArgs({ options: { "data-root": { type: "string" }, since: { type: "string" }, "quiet-seconds": { type: "string" } } });
    if (!values["data-root"]?.startsWith("/")) throw new Error("--data-root must be an absolute path");
    const quiet = values["quiet-seconds"] === undefined ? 0 : Number(values["quiet-seconds"]);
    console.log(JSON.stringify(await pendingSessions({ dataRoot: values["data-root"], since: values.since, quietSeconds: quiet })));
  } catch (error) {
    console.error(`pending: ${error.message}`);
    process.exit(2);
  }
}
