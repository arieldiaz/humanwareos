import fs from "node:fs";
import path from "node:path";
import {SUPPORTED_VERSION} from "./slack-plugin-root.mjs";

// Stock persists raw channel ingress payloads (a Slack Events API body carries `token`) to
// payload_json and prints them from `channels dead-letters --json`. Redact credential-shaped keys
// before persistence and in that output. Idempotent; fails closed when the version or an anchor
// changed.

const distDir = process.env.OPENCLAW_CORE_DIST || path.join(process.env.OPENCLAW_PACKAGE_ROOT || "/opt/homebrew/lib/node_modules/openclaw", "dist");
const coreVersion = JSON.parse(fs.readFileSync(path.join(distDir, "..", "package.json"), "utf8")).version;
if (coreVersion !== SUPPORTED_VERSION) throw new Error(`Unsupported OpenClaw core version ${coreVersion}; review the ingress redaction patch.`);

const secretKey = "/^(?:token|authorization|cookie|x-slack-signature)$/i";
const redactJson = (expr) => `JSON.parse(JSON.stringify(${expr},(key,value)=>${secretKey}.test(key)?"[REDACTED]":value))`;

function patchBundle(pattern, region, marker, pairs) {
  const files = fs.readdirSync(distDir).filter((name) => pattern.test(name)).map((name) => path.join(distDir, name)).filter((file) => fs.readFileSync(file, "utf8").includes(region));
  if (files.length !== 1) throw new Error(`Expected one OpenClaw bundle containing ${region}, found ${files.length}; review the installed version.`);
  let source = fs.readFileSync(files[0], "utf8");
  if (source.includes(marker)) return "alreadyPatched";
  for (const [before, after] of pairs) {
    if (source.split(before).length !== 2) throw new Error(`OpenClaw anchor missing in ${path.basename(files[0])}; review the installed version.`);
    source = source.replace(before, () => after);
  }
  fs.writeFileSync(files[0], source);
  return "patched";
}

const queueRegion = "//!src/channels/message/ingress-queue.ts";
const queueMarker = "// humanware:redact-ingress-secrets";
const deadLetterRegion = "//!src/commands/channels/dead-letters.ts";
const result = {
  queue: patchBundle(/^ingress-queue-.*\.mjs$/, queueRegion, queueMarker, [
    [queueRegion, `${queueRegion}\n${queueMarker}\nfunction redactIngressSecrets(value){if(Array.isArray(value))return value.map(redactIngressSecrets);if(!value||typeof value!=="object")return value;return Object.fromEntries(Object.entries(value).map(([key,nested])=>[key,${secretKey}.test(key)?"[REDACTED]":redactIngressSecrets(nested)]))}`],
    ["payloadJson:JSON.stringify(e.payload)", "payloadJson:JSON.stringify(redactIngressSecrets(e.payload))"],
  ]),
  deadLetters: patchBundle(/^dead-letters-.*\.mjs$/, deadLetterRegion, "humanware:redact-dead-letter-secrets", [
    [deadLetterRegion, `${deadLetterRegion}\n// humanware:redact-dead-letter-secrets`],
    ["defaultRuntime.writeJson({channelId:t,accountId:n,deadLetters:i})", `defaultRuntime.writeJson({channelId:t,accountId:n,deadLetters:${redactJson("i")}})`],
    ["defaultRuntime.writeJson({channelId:n,accountId:r,eventId:e,result:a})", `defaultRuntime.writeJson({channelId:n,accountId:r,eventId:e,result:${redactJson("a")}})`],
  ]),
};
console.log(JSON.stringify(result));
