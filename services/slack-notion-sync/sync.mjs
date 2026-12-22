#!/usr/bin/env node

import fs from "node:fs";
import path from "node:path";
import process from "node:process";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { fileURLToPath, pathToFileURL } from "node:url";

const DATA_ROOT = process.env.HUMANWARE_DATA_ROOT || null;
const INPUT_PATH = process.env.SLACK_NOTION_INPUT
  || (DATA_ROOT ? path.join(DATA_ROOT, "generated/sessions/current.json") : null);
const RECORDS_ROOT = process.env.SLACK_NOTION_RECORDS_ROOT
  || (DATA_ROOT ? path.join(DATA_ROOT, "generated/sessions") : null);
const STATE_PATH = process.env.SLACK_NOTION_STATE
  || (DATA_ROOT ? path.join(DATA_ROOT, "operations/slack-notion-sync/state.json") : null);
const EVENTS_PATH = process.env.SLACK_NOTION_EVENTS
  || (DATA_ROOT ? path.join(DATA_ROOT, "operations/slack-notion-sync/events.jsonl") : null);
const COMMANDS_PATH = process.env.SLACK_NOTION_COMMANDS
  || (DATA_ROOT ? path.join(DATA_ROOT, "operations/slack-notion-sync/commands.jsonl") : null);
const REVIEW_PATH = process.env.SLACK_NOTION_REVIEW
  || (DATA_ROOT ? path.join(DATA_ROOT, "operations/slack-notion-sync/manual-review.jsonl") : null);
const MIGRATION_BASELINE_PATH = process.env.SLACK_NOTION_MIGRATION_BASELINE
  || (DATA_ROOT ? path.join(DATA_ROOT, "operations/slack-notion-sync/migration-baseline.json") : null);
// Rewritten at every session change; the session projection is built when it changes, not on a timer.
const CHANGE_MARKER = process.env.SLACK_NOTION_CHANGE_MARKER
  || (DATA_ROOT ? path.join(DATA_ROOT, "generated/sessions/.changed") : null);
const SUMMARY_BASE_URL = (process.env.SLACK_NOTION_SUMMARY_BASE_URL || "").replace(/\/$/, "");
const NOTION_DATA_SOURCE_ID = process.env.NOTION_DATA_SOURCE_ID || null;
const NOTION_API_VERSION = process.env.NOTION_API_VERSION || "2026-03-11";
const MAX_INPUT_AGE_MS = Number(process.env.SLACK_NOTION_MAX_INPUT_AGE_MS ?? 300_000);
const FULL_SYNC_INTERVAL_MS = Number(process.env.SLACK_NOTION_FULL_SYNC_INTERVAL_MS ?? 21_600_000);
const NOTION_WRITE_DELAY_MS = Number(process.env.SLACK_NOTION_WRITE_DELAY_MS ?? 350);
const EVENT_DEBOUNCE_MS = Number(process.env.SLACK_NOTION_EVENT_DEBOUNCE_MS ?? 2_000);
const MIGRATION_WRITEBACK = process.env.SLACK_NOTION_MIGRATION_WRITEBACK === "1";
// A command older than this is never applied and its id is forgotten a day later, so neither the processed
// list nor a replay of the journal grows with the journal.
const COMMAND_MAX_AGE_MS = 7 * 86_400_000;
const commandExpired = (command, now) => now.getTime() - new Date(command.observedAt).getTime() > COMMAND_MAX_AGE_MS;
const HUMAN_STATUS_ACTORS = new Set(String(process.env.SLACK_HUMAN_STATUS_ACTORS || "")
  .split(",").map((value) => value.trim()).filter(Boolean));

const STATUS_BY_REACTION = {
  arrows_counterclockwise: "🔄 Working",
  raised_hand: "✋ Act",
  hand: "✋ Act",
  calendar: "🗓️ Scheduled",
  construction: "🚧 Waiting",
  white_check_mark: "✅ Closed",
};
const RESTING_STATUSES = new Set([STATUS_BY_REACTION.raised_hand, STATUS_BY_REACTION.calendar, STATUS_BY_REACTION.construction]);
const NON_MESSAGE_ROOT_SUBTYPES = new Set([
  "channel_archive",
  "channel_convert_to_public",
  "channel_join",
  "channel_leave",
  "channel_name",
  "channel_posting_permissions",
  "channel_purpose",
  "channel_topic",
  "channel_unarchive",
  "group_archive",
  "group_join",
  "group_leave",
  "group_name",
  "group_purpose",
  "group_topic",
  "group_unarchive",
  "message_deleted",
  "message_changed",
  "tabbed_canvas_updated",
  "tombstone",
]);

export function missingRequiredConfig({ dryRun = false } = {}) {
  const missing = [];
  if (!INPUT_PATH) missing.push("HUMANWARE_DATA_ROOT or SLACK_NOTION_INPUT");
  if (!RECORDS_ROOT) missing.push("HUMANWARE_DATA_ROOT or SLACK_NOTION_RECORDS_ROOT");
  if (!STATE_PATH) missing.push("HUMANWARE_DATA_ROOT or SLACK_NOTION_STATE");
  if (!EVENTS_PATH) missing.push("HUMANWARE_DATA_ROOT or SLACK_NOTION_EVENTS");
  if (!COMMANDS_PATH) missing.push("HUMANWARE_DATA_ROOT or SLACK_NOTION_COMMANDS");
  if (!REVIEW_PATH) missing.push("HUMANWARE_DATA_ROOT or SLACK_NOTION_REVIEW");
  if (!SUMMARY_BASE_URL) missing.push("SLACK_NOTION_SUMMARY_BASE_URL");
  if (!NOTION_DATA_SOURCE_ID) missing.push("NOTION_DATA_SOURCE_ID");
  if (!HUMAN_STATUS_ACTORS.size) missing.push("SLACK_HUMAN_STATUS_ACTORS");
  if (!dryRun && !process.env.SLACK_BOT_TOKEN) missing.push("SLACK_BOT_TOKEN");
  if (!dryRun && MIGRATION_WRITEBACK && !process.env.SLACK_NOTION_SECONDARY_BOT_TOKEN) missing.push("SLACK_NOTION_SECONDARY_BOT_TOKEN");
  if (!dryRun && !process.env.NOTION_TOKEN) missing.push("NOTION_TOKEN");
  return missing;
}

export function isMainModule(moduleUrl, entrypoint) {
  if (!entrypoint) return false;
  let resolved = entrypoint;
  try { resolved = fs.realpathSync(entrypoint); } catch {}
  return moduleUrl === pathToFileURL(resolved).href;
}

export function isSlackMessageRoot(message) {
  return Boolean(message?.ts)
    && (!message.thread_ts || message.thread_ts === message.ts)
    && !NON_MESSAGE_ROOT_SUBTYPES.has(message.subtype);
}

export function slackPermalink(workspaceUrl, channelId, threadTs) {
  const base = String(workspaceUrl || "").replace(/\/$/, "");
  return `${base}/archives/${channelId}/p${String(threadTs).replace(".", "")}`;
}

export function rootFingerprint(channelName, root, status = statusFromRoot(root, HUMAN_STATUS_ACTORS)) {
  const relevant = {
    channelName,
    text: root.text || "",
    replyCount: Number(root.reply_count || 0),
    latestReply: root.latest_reply || root.ts,
    status,
  };
  return createHash("sha256").update(JSON.stringify(relevant)).digest("hex");
}

function decodeEntities(value) {
  return value
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&amp;/g, "&");
}

export function titleFromSlackText(text, limit = 80) {
  const cleaned = decodeEntities(String(text || ""))
    .replace(/<@[A-Z0-9]+(?:\|[^>]+)?>/gi, " ")
    .replace(/<![^>]+>/g, " ")
    .replace(/<#[A-Z0-9]+(?:\|[^>]+)?>/gi, " ")
    .replace(/<https?:\/\/[^>|]+(?:\|([^>]+))?>/gi, (_match, label) => label ? ` ${label} ` : " ")
    .replace(/https?:\/\/\S+/gi, " ")
    .replace(/[\n\r\t]+/g, " ")
    .replace(/[*_~`]+/g, "")
    .replace(/\s+/g, " ")
    .trim();
  if (!cleaned) return "Untitled Slack thread";
  if (cleaned.length <= limit) return cleaned;
  return cleaned.slice(0, limit).trimEnd();
}

export function statusesFromRoot(root, actorIds = HUMAN_STATUS_ACTORS) {
  const names = new Set();
  for (const reaction of root?.reactions ?? []) {
    const canonical = reaction.name === "hand" ? "raised_hand" : reaction.name;
    if (!STATUS_BY_REACTION[canonical]) continue;
    if ((reaction.users ?? []).some((userId) => actorIds.has(userId))) names.add(canonical);
  }
  return [...names].sort();
}

export function statusFromRoot(root, actorIds = HUMAN_STATUS_ACTORS) {
  const statuses = statusesFromRoot(root, actorIds);
  return statuses.length === 1 ? STATUS_BY_REACTION[statuses[0]] : null;
}

export function humanClaimedStatus(root, actorIds = HUMAN_STATUS_ACTORS) {
  return statusFromRoot(root, actorIds);
}

export function migratedStatusForThread(threadKey, root, baselineStatuses = {}, migrationClaims = {}, actorIds = HUMAN_STATUS_ACTORS) {
  const statuses = statusesFromRoot(root, actorIds);
  if (statuses.length === 1) return STATUS_BY_REACTION[statuses[0]];
  if (statuses.length > 1 || migrationClaims[threadKey]) return null;
  return baselineStatuses[threadKey] ?? null;
}

export function effectiveStatusForThread(
  threadKey,
  root,
  baselineStatuses = {},
  migrationClaims = {},
  humanActorIds = HUMAN_STATUS_ACTORS,
  managedBotIds = new Set(),
) {
  const humanStatuses = statusesFromRoot(root, humanActorIds);
  if (humanStatuses.length === 1) return STATUS_BY_REACTION[humanStatuses[0]];
  if (humanStatuses.length > 1) return null;
  const botStatuses = statusesFromRoot(root, managedBotIds);
  if (botStatuses.length === 1) return STATUS_BY_REACTION[botStatuses[0]];
  if (botStatuses.length > 1 || migrationClaims[threadKey]) return null;
  return baselineStatuses[threadKey] ?? null;
}

export function notionMigrationCommand(threadKey, notionStatus, observed, baselineStatuses = {}, migrationClaims = {}, migrationOwners = {}, humanStatuses = []) {
  if (!(threadKey in baselineStatuses) || humanStatuses.length) return null;
  const owner = migrationOwners[threadKey] || (migrationClaims[threadKey] ? "human" : null);
  if (owner === "human" || observed?.projectedStatus === undefined || notionStatus === observed.projectedStatus) return null;
  const accepted = new Set([...Object.values(STATUS_BY_REACTION), null]);
  if (!accepted.has(notionStatus)) return null;
  return {status: notionStatus};
}

export function isoFromSlackTs(ts) {
  const seconds = Number(ts);
  if (!Number.isFinite(seconds)) return null;
  return new Date(seconds * 1000).toISOString();
}

function formatDuration(milliseconds) {
  let minutes = Math.max(0, Math.round(Number(milliseconds || 0) / 60_000));
  const hours = Math.floor(minutes / 60);
  minutes %= 60;
  if (hours && minutes) return `${hours}h ${minutes}m`;
  if (hours) return `${hours}h`;
  if (minutes) return `${minutes}m`;
  return "<1m";
}

function moneyForSession(session) {
  let total = 0;
  let estimated = 0;
  let unavailable = 0;
  let currency = null;
  for (const item of session.spend || []) {
    unavailable += Number(item.unavailable || 0);
    estimated += Number(item.estimated || 0);
    total += Number(item.exact || 0) + Number(item.estimated || 0);
    currency ||= item.currency || null;
  }
  if (unavailable && total === 0) return "$—";
  // An estimate is what the observed tokens cost at API list price, not a bill.
  const basis = estimated ? " list-price equivalent" : "";
  if (currency && currency !== "USD") return `${currency} ${total.toFixed(2)}${basis}`;
  return `$${total.toFixed(2)}${basis}`;
}

export function sessionStats(session, replyCount, record = {}) {
  const details = Array.isArray(record.details) ? record.details : [];
  const runs = new Set(details.map((item) => item.runId).filter(Boolean));
  const fallbackRuns = new Set((session.events || []).map((item) => item.runId).filter(Boolean));
  const count = runs.size || fallbackRuns.size || 1;
  const sessionMessages = details.filter((item) => ["message", "prompt.submitted", "model.completed"].includes(item.type)).length;
  const messages = sessionMessages || Number(replyCount || 0) + 1;
  return `${count} session${count === 1 ? "" : "s"} · ${messages} msg${messages === 1 ? "" : "s"} · ${formatDuration(session.runtimeMs)} · ${moneyForSession(session)}`;
}

function textProperty(value) {
  return { rich_text: value ? [{ type: "text", text: { content: String(value) } }] : [] };
}

function titleProperty(value) {
  return { title: [{ type: "text", text: { content: value } }] };
}

function dateProperty(value) {
  return { date: value ? { start: value } : null };
}

export function notionProperties(row, previous = null, now = new Date().toISOString()) {
  const previousStatus = previous?.status ?? null;
  const statusChanged = row.status === previousStatus
    ? previous?.statusChanged ?? null
    : row.statusChanged || now;
  return {
    Title: titleProperty(row.title),
    Status: { select: row.status ? { name: row.status } : null },
    "Slack link": { url: row.slackLink },
    Channel: { select: row.channel ? { name: row.channel } : null },
    "Channel ID": textProperty(row.channelId),
    Started: dateProperty(row.started),
    "Last activity": dateProperty(row.lastActivity),
    Replies: { number: row.replies },
    "Status changed": dateProperty(statusChanged),
    "Session stats": textProperty(row.sessionStats),
    "Session summary": { url: row.sessionSummary },
    "Thread key": textProperty(row.threadKey),
  };
}

function propertyText(property) {
  return (property?.rich_text || property?.title || []).map((item) => item.plain_text || "").join("");
}

export function existingRowFromPage(page) {
  const properties = page.properties || {};
  return {
    pageId: page.id,
    threadKey: propertyText(properties["Thread key"]),
    status: properties.Status?.select?.name ?? null,
    statusChanged: properties["Status changed"]?.date?.start ?? null,
  };
}

function readJson(filePath, fallback = null) {
  try {
    return JSON.parse(fs.readFileSync(filePath, "utf8"));
  } catch (error) {
    if (error.code === "ENOENT") return fallback;
    throw error;
  }
}

function atomicJson(filePath, value) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true, mode: 0o700 });
  const temporary = `${filePath}.${process.pid}.tmp`;
  fs.writeFileSync(temporary, `${JSON.stringify(value, null, 2)}\n`, { mode: 0o600 });
  fs.renameSync(temporary, filePath);
}

async function apiJson(url, options, label) {
  for (let attempt = 0; attempt < 4; attempt += 1) {
    const response = await fetch(url, options);
    const body = await response.json();
    if (response.ok && body.ok !== false) return body;
    const retryable = response.status === 429 || response.status >= 500;
    if (!retryable || attempt === 3) throw new Error(`${label} failed: ${body.message || body.error || response.status}`);
    const retryAfter = Math.min(10, Math.max(1, Number(response.headers.get("retry-after") || 2 ** attempt)));
    await new Promise((resolve) => setTimeout(resolve, retryAfter * 1000));
  }
  throw new Error(`${label} failed after retries`);
}

async function slack(method, query = {}) {
  const url = new URL(`https://slack.com/api/${method}`);
  for (const [key, value] of Object.entries(query)) url.searchParams.set(key, value);
  return apiJson(url, { headers: { Authorization: `Bearer ${process.env.SLACK_BOT_TOKEN}` } }, `Slack ${method}`);
}

async function slackWrite(token, method, query = {}) {
  return apiJson(`https://slack.com/api/${method}`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/x-www-form-urlencoded",
    },
    body: new URLSearchParams(query),
  }, `Slack ${method}`);
}

async function managedStatusBots() {
  const candidates = [
    {name: process.env.SLACK_NOTION_PRIMARY_BOT_NAME || "primary", token: process.env.SLACK_BOT_TOKEN},
    {name: process.env.SLACK_NOTION_SECONDARY_BOT_NAME || "secondary", token: process.env.SLACK_NOTION_SECONDARY_BOT_TOKEN},
  ].filter(({token}, index, all) => token && all.findIndex((item) => item.token === token) === index);
  return Promise.all(candidates.map(async (candidate) => {
    const authentication = await apiJson("https://slack.com/api/auth.test", {
      headers: {Authorization: `Bearer ${candidate.token}`},
    }, `Slack ${candidate.name} auth.test`);
    return {...candidate, userId: authentication.user_id};
  }));
}

function reactionForStatus(status) {
  return Object.entries(STATUS_BY_REACTION).find(([name, label]) => name !== "hand" && label === status)?.[0] ?? null;
}

// The adapter can copy a routing key into the panel on a follow-up. Use the
// exact root already fetched for this transition, never a channel-wide sweep.
export async function repairThreadTitle({root, channelId, channelName}, bots, write = slackWrite) {
  const session = root.agent_session;
  if (!session?.title || !root.text?.trim() || !isSlackMessageRoot(root)) return;
  const id = channelId.toLowerCase();
  const key = `slack:channel:${id}:thread:${root.ts}`;
  const generated = [key, `slack:g-${id}`].some(value => session.title === value || session.title === value.replaceAll(":", "_"));
  const room = session.title.match(/^slack[:_][a-z0-9-]+-[#_]([a-z0-9_-]+)$/i);
  // OpenClaw's own panel label: "Slack thread #room[ (assistant root)][: first 80 characters]".
  const label = session.title.match(/^Slack thread [#_]([a-z0-9_-]+)(?: \(assistant root\))?(?::.*)?$/i);
  const labelled = label && [channelName, channelId].some(name => name?.toLowerCase() === label[1].toLowerCase());
  if (!generated && !labelled && (!room || room[1] !== channelName)) return;
  // A bot-posted root is renamed by its author. A human-posted root takes a participating bot's token, only for the label.
  const participates = b => session.agent_bot_user_ids?.includes(b.userId);
  const bot = bots.find(b => b.userId === root.user && participates(b)) ?? (labelled ? bots.find(participates) : undefined);
  if (!bot) return;
  const title = root.text.replaceAll("&lt;", "<").replaceAll("&gt;", ">").replaceAll("&amp;", "&")
    .replaceAll(";", ",").replace(/\s+/g, " ").trim().slice(0, 200).replace(/[\uD800-\uDBFF]$/, "");
  if (title && title !== session.title) await write(bot.token, "agents.sessions.rename", {channel_id: channelId, thread_ts: root.ts, title});
}

export async function writeManagedBotStatus(root, channelId, threadTs, status, bots, preferredName = null, callSlackWrite = slackWrite) {
  const desired = reactionForStatus(status);
  const held = [];
  for (const bot of bots) {
    for (const reaction of root.reactions ?? []) {
      if (!STATUS_BY_REACTION[reaction.name] || !(reaction.users ?? []).includes(bot.userId)) continue;
      held.push({bot, reaction: reaction.name});
    }
  }
  const selected = held.find(({bot}) => bot.name === preferredName)?.bot
    || held[0]?.bot
    || bots.find(({name}) => name === preferredName)
    || bots[0];
  for (const item of held) {
    if (item.bot === selected && STATUS_BY_REACTION[item.reaction] === status) continue;
    await callSlackWrite(item.bot.token, "reactions.remove", {channel: channelId, timestamp: threadTs, name: item.reaction});
  }
  if (desired && !held.some(({bot, reaction}) => bot === selected && STATUS_BY_REACTION[reaction] === status)) {
    await callSlackWrite(selected.token, "reactions.add", {channel: channelId, timestamp: threadTs, name: desired});
  }
  return selected?.name ?? null;
}

// A thread's mode (⚡ execution, 🧠 brainstorm) is a bot-owned default beside a human's choice and never part of status.
// The bot holds only ⚡; a human's mode reaction wins, so the bot removes its own reaction that differs from it and
// never touches the human's. With no human mode the bot's ⚡ is the default again. A closed root holds no bot mode:
// `status` is the one being projected, else the root's own (the human's, then the bots').
const MODE_REACTIONS = ["zap", "brain"];
export async function writeManagedBotMode(root, channelId, threadTs, bots, humanActorIds = HUMAN_STATUS_ACTORS, preferredName = null, callSlackWrite = slackWrite, status) {
  const closed = (status ?? statusFromRoot(root, humanActorIds) ?? statusFromRoot(root, new Set(bots.map((bot) => bot.userId)))) === STATUS_BY_REACTION.white_check_mark;
  const holders = (name) => (root.reactions ?? []).filter((reaction) => reaction.name === name).flatMap((reaction) => reaction.users ?? []);
  const human = new Set(MODE_REACTIONS.filter((name) => holders(name).some((userId) => humanActorIds.has(userId))));
  const held = bots.flatMap((bot) => MODE_REACTIONS.filter((name) => holders(name).includes(bot.userId)).map((name) => ({bot, name})));
  for (const {bot, name} of held) {
    if (closed || (human.size ? !human.has(name) : name !== "zap")) await callSlackWrite(bot.token, "reactions.remove", {channel: channelId, timestamp: threadTs, name});
  }
  if (closed || human.size || held.some(({name}) => name === "zap")) return;
  const selected = held[0]?.bot ?? bots.find(({name}) => name === preferredName) ?? bots[0];
  if (selected) await callSlackWrite(selected.token, "reactions.add", {channel: channelId, timestamp: threadTs, name: "zap"});
}

export async function discoverSlackRoots(callSlack = slack) {
  const authentication = await callSlack("auth.test");
  const workspaceUrl = authentication.url;
  if (!workspaceUrl) throw new Error("Slack auth.test did not return a workspace URL");
  const channels = [];
  let cursor = null;
  do {
    const page = await callSlack("conversations.list", {
      types: "public_channel,private_channel",
      exclude_archived: "false",
      limit: "200",
      ...(cursor ? { cursor } : {}),
    });
    channels.push(...(page.channels || []).filter((channel) => channel.is_member));
    cursor = page.response_metadata?.next_cursor || null;
  } while (cursor);

  const roots = [];
  for (const channel of channels) {
    cursor = null;
    do {
      const page = await callSlack("conversations.history", {
        channel: channel.id,
        limit: "200",
        inclusive: "true",
        ...(cursor ? { cursor } : {}),
      });
      for (const root of page.messages || []) {
        if (!isSlackMessageRoot(root)) continue;
        roots.push({
          channelId: channel.id,
          channelName: channel.name || channel.id,
          root,
          slackLink: slackPermalink(workspaceUrl, channel.id, root.ts),
        });
      }
      cursor = page.response_metadata?.next_cursor || null;
    } while (cursor);
  }
  return { channels: channels.length, roots };
}

export async function discoverSlackRoot(channelId, threadTs, callSlack = slack) {
  const [authentication, channel, page] = await Promise.all([
    callSlack("auth.test"),
    callSlack("conversations.info", {channel: channelId}),
    callSlack("conversations.history", {
      channel: channelId,
      oldest: threadTs,
      latest: threadTs,
      inclusive: "true",
      limit: "1",
    }),
  ]);
  const root = (page.messages ?? []).find((message) => message.ts === threadTs);
  if (!root || !isSlackMessageRoot(root)) return null;
  return {
    channelId,
    channelName: channel.channel?.name || channelId,
    root,
    slackLink: slackPermalink(authentication.url, channelId, threadTs),
  };
}

export function pendingStatusEvents(text, state, now = new Date()) {
  const processed = state.processedEvents ?? {};
  const byThread = new Map();
  const source = String(text ?? "");
  const lines = source.split("\n");
  for (const [index, line] of lines.entries()) {
    if (!line.trim()) continue;
    let event;
    try {
      event = JSON.parse(line);
    } catch (error) {
      if (index === lines.length - 1 && !source.endsWith("\n")) continue;
      throw error;
    }
    if (!event.id || processed[event.id] || !event.channelId || !event.messageTs) continue;
    // A mode event is its own group: it never merges with, replaces, or stands in for a status event.
    const key = `${event.channelId}:${event.messageTs}${event.kind === "mode" ? "#mode" : ""}`;
    const group = byThread.get(key) ?? [];
    group.push(event);
    byThread.set(key, group);
  }
  const ready = [];
  for (const [groupKey, events] of byThread) {
    const threadKey = groupKey.replace(/#mode$/, "");
    events.sort((a, b) => String(a.observedAt).localeCompare(String(b.observedAt)));
    const latest = events.at(-1);
    const observedAt = new Date(latest.observedAt);
    if (Number.isNaN(observedAt.getTime()) || now.getTime() - observedAt.getTime() < EVENT_DEBOUNCE_MS) continue;
    ready.push({threadKey, event: latest, ids: [...new Set(events.map((event) => event.id))]});
  }
  return ready;
}

export function hasUnprocessedStatusEvents(text, state) {
  const processed = state.processedEvents ?? {};
  const source = String(text ?? "");
  const lines = source.split("\n");
  for (const [index, line] of lines.entries()) {
    if (!line.trim()) continue;
    try {
      const event = JSON.parse(line);
      if (event.id && !processed[event.id]) return true;
    } catch (error) {
      if (index === lines.length - 1 && !source.endsWith("\n")) continue;
      throw error;
    }
  }
  return false;
}

// A status the owner asked for (`hold`) stays until the thread's next run. The journal alone says so: a
// resting status that a run's end or the scheduler queues behind it is never pending, and any other command,
// a run start first of all, ends the hold.
export function pendingStatusCommands(text, state, now = new Date()) {
  const processed = state.processedCommands ?? {};
  const commands = [], held = new Set();
  const source = String(text ?? "");
  const lines = source.split("\n");
  for (const [index, line] of lines.entries()) {
    if (!line.trim()) continue;
    try {
      const command = JSON.parse(line);
      if (!command.id || !command.channelId || !command.messageTs) continue;
      if (![...Object.values(STATUS_BY_REACTION), null].includes(command.status)) continue;
      const threadKey = `${command.channelId}:${command.messageTs}`;
      if (!command.hold && held.has(threadKey) && RESTING_STATUSES.has(command.status)) continue;
      if (command.hold) held.add(threadKey); else held.delete(threadKey);
      if (processed[command.id] || commandExpired(command, now)) continue;
      commands.push(command);
    } catch (error) {
      if (index === lines.length - 1 && !source.endsWith("\n")) continue;
      throw error;
    }
  }
  return commands;
}

// Run lifecycle queues a command per transition. Only the newest one for a root is worth a Slack write. A
// conditional command behind a pending one is judged against the status that one leaves, not against a root
// it has not reached yet: it replaces the pending command when `when` names that status and is dropped otherwise.
// `when` is a status or a list of them; commands journaled before the list carry one string.
const whenNames = (when, status) => [when].flat().includes(status);
export function latestStatusCommands(commands) {
  const byThread = new Map();
  for (const command of commands) {
    const threadKey = `${command.channelId}:${command.messageTs}`;
    const pending = byThread.get(threadKey);
    const {when, ...unconditional} = command;
    const next = !pending || when === undefined ? command
      : !whenNames(when, pending.command.status) ? pending.command
      : pending.command.when === undefined ? unconditional : {...unconditional, when: pending.command.when};
    byThread.delete(threadKey);
    byThread.set(threadKey, {threadKey, command: next, ids: [...(pending?.ids ?? []), command.id]});
  }
  return [...byThread.values()];
}

// A command with `when` applies only while the managed bots hold exactly one of the statuses it names, so a write
// that lost a race with a newer status changes nothing.
export function statusCommandApplies(command, root, humanActorIds, managedBotIds) {
  if (statusesFromRoot(root, humanActorIds).length) return false;
  return command.when === undefined || whenNames(command.when, effectiveStatusForThread("", root, {}, {}, humanActorIds, managedBotIds));
}

function readText(filePath, fallback = "") {
  try {
    return fs.readFileSync(filePath, "utf8");
  } catch (error) {
    if (error.code === "ENOENT") return fallback;
    throw error;
  }
}

function appendJsonLine(filePath, value) {
  fs.mkdirSync(path.dirname(filePath), {recursive: true, mode: 0o700});
  fs.appendFileSync(filePath, `${JSON.stringify(value)}\n`, {mode: 0o600});
}

let nextNotionWriteAt = 0;
async function notion(endpoint, { method = "GET", body } = {}) {
  const isWrite = method === "PATCH" || (method === "POST" && endpoint === "pages");
  if (isWrite && NOTION_WRITE_DELAY_MS > 0) {
    const wait = Math.max(0, nextNotionWriteAt - Date.now());
    if (wait) await new Promise((resolve) => setTimeout(resolve, wait));
    nextNotionWriteAt = Date.now() + NOTION_WRITE_DELAY_MS;
  }
  return apiJson(`https://api.notion.com/v1/${endpoint}`, {
    method,
    headers: {
      Authorization: `Bearer ${process.env.NOTION_TOKEN}`,
      "Notion-Version": NOTION_API_VERSION,
      "Content-Type": "application/json",
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  }, `Notion ${method} ${endpoint}`);
}

async function existingNotionRows() {
  const rows = new Map();
  let cursor = null;
  do {
    const page = await notion(`data_sources/${NOTION_DATA_SOURCE_ID}/query`, {
      method: "POST",
      body: { page_size: 100, ...(cursor ? { start_cursor: cursor } : {}) },
    });
    for (const result of page.results || []) {
      const row = existingRowFromPage(result);
      if (row.threadKey) rows.set(row.threadKey, row);
    }
    cursor = page.has_more ? page.next_cursor : null;
  } while (cursor);
  return rows;
}

async function existingNotionRow(threadKey) {
  const page = await notion(`data_sources/${NOTION_DATA_SOURCE_ID}/query`, {
    method: "POST",
    body: {
      page_size: 2,
      filter: {property: "Thread key", rich_text: {equals: threadKey}},
    },
  });
  if ((page.results ?? []).length > 1) throw new Error(`duplicate Notion Thread key: ${threadKey}`);
  return page.results?.[0] ? existingRowFromPage(page.results[0]) : null;
}

export async function notionSelectOptionWriter(propertyName, callNotion = notion) {
  const source = await callNotion(`data_sources/${NOTION_DATA_SOURCE_ID}`);
  const property = source.properties?.[propertyName];
  if (!property?.select) throw new Error(`Notion ${propertyName} property must be a select`);
  const options = (property.select.options || []).map((option) => ({
    name: option.name,
    color: option.color || "default",
  }));
  const names = new Set(options.map((option) => option.name));
  return async (name) => {
    if (!name || names.has(name)) return;
    options.push({ name, color: "default" });
    await callNotion(`data_sources/${NOTION_DATA_SOURCE_ID}`, {
      method: "PATCH",
      body: { properties: { [propertyName]: { select: { options } } } },
    });
    names.add(name);
  };
}

export function buildRowFromRoot(discovered, session = null, now = new Date().toISOString(), statusObservedAt = now, projectedStatus) {
  const { channelId, channelName, root, slackLink } = discovered;
  const record = session?.record ? readJson(path.join(RECORDS_ROOT, session.record), {}) : {};
  const replyCount = Number(root.reply_count || 0);
  const status = projectedStatus === undefined ? statusFromRoot(root) : projectedStatus;
  const summaryName = session
    ? path.basename(session.summaryMarkdown || (session.record || "").replace(/\.json$/, ".md"))
    : null;
  return {
    title: titleFromSlackText(root.text),
    status,
    slackLink,
    channel: channelName,
    channelId,
    started: isoFromSlackTs(root.ts),
    lastActivity: isoFromSlackTs(root.latest_reply || root.ts),
    replies: replyCount,
    statusChanged: statusObservedAt,
    sessionStats: session ? sessionStats(session, replyCount, record) : null,
    sessionSummary: summaryName ? `${SUMMARY_BASE_URL}/${encodeURIComponent(summaryName)}` : null,
    threadKey: `${channelId}:${root.ts}`,
  };
}

async function upsertRow(row, previous, now) {
  const properties = notionProperties(row, previous, now);
  if (previous?.pageId) {
    await notion(`pages/${previous.pageId}`, { method: "PATCH", body: { properties } });
    return {action: "updated", pageId: previous.pageId};
  }
  const page = await notion("pages", {
    method: "POST",
    body: { parent: { type: "data_source_id", data_source_id: NOTION_DATA_SOURCE_ID }, properties },
  });
  return {action: "created", pageId: page.id};
}

// A close appends one of these; the entry it writes comes from the sealed session folder, not the session projection.
export function pendingSealCommands(text, state, now = new Date()) {
  const processed = state.processedCommands ?? {};
  return String(text ?? "").split("\n").flatMap((line) => {
    try {
      const command = JSON.parse(line);
      return command?.kind === "seal" && command.id && !processed[command.id] && command.channelId && command.messageTs
        && command.session && command.closeId && command.folder && !commandExpired(command, now) ? [command] : [];
    } catch {
      return [];
    }
  });
}

export function sealedSessionStats(folder) {
  const session = readJson(path.join(folder, "session.json"), {}) ?? {};
  const usage = readJson(path.join(folder, "usage.json"), {}) ?? {};
  const thread = readJson(path.join(folder, "slack-thread.json"), {}) ?? {};
  const windows = session.openclaw?.windows?.length || 1;
  const messages = Number(thread.messageCount ?? 0);
  const stamps = (thread.messages ?? []).map((message) => Number(message.ts)).filter(Number.isFinite);
  const elapsed = stamps.length ? (Math.max(...stamps) - Math.min(...stamps)) * 1000 : 0;
  const tokens = Object.entries(usage.totals ?? {}).reduce((sum, [name, count]) => name === "total" ? sum : sum + (Number(count) || 0), 0);
  const compact = tokens >= 1e6 ? `${(tokens / 1e6).toFixed(1)}M` : tokens >= 1e3 ? `${Math.round(tokens / 1e3)}k` : String(tokens);
  return `${windows} session${windows === 1 ? "" : "s"} · ${messages} msg${messages === 1 ? "" : "s"} · ${formatDuration(elapsed)} · ${compact} tokens`;
}

export function sealedRow(discovered, command, now, status) {
  const summaryName = `${createHash("sha256").update(command.session).digest("hex").slice(0, 24)}.md`;
  return {...buildRowFromRoot(discovered, null, now, now, status), sessionStats: sealedSessionStats(command.folder),
    sessionSummary: `${SUMMARY_BASE_URL}/${encodeURIComponent(summaryName)}`};
}

// Step f's outcome, page id included, goes into the folder's close.json through the folder's own writer,
// which ships beside this service in the framework tree.
const SESSION_RECORDS = fileURLToPath(new URL("../../ops/session-records/session_records.py", import.meta.url));
export function recordSealStep(command, step, {dataRoot = DATA_ROOT, run = execFileSync} = {}) {
  if (!dataRoot) throw new Error("HUMANWARE_DATA_ROOT is required to record a close step");
  run("python3", [SESSION_RECORDS, "--data-root", dataRoot, "seal", "--session", command.session],
    {input: JSON.stringify({closeId: command.closeId, steps: {notion: step}}), stdio: ["pipe", "pipe", "pipe"]});
}

function changedAtMs(file) {
  try { return file ? fs.statSync(file).mtimeMs : null; } catch { return null; }
}

// With a change marker, the projection is current when it was built after the last change, however long ago,
// or while that change is younger than the age bound (its build is still running); without one, the bound is on age.
export function validateInput(input, now = new Date(), changedAt = changedAtMs(CHANGE_MARKER)) {
  if (!input || !Array.isArray(input.sessions)) throw new Error("input sessions array is required");
  const generatedAt = new Date(input.generatedAt);
  if (Number.isNaN(generatedAt.getTime())) throw new Error("input generatedAt is invalid");
  const age = now.getTime() - generatedAt.getTime();
  const behind = changedAt == null ? age > MAX_INPUT_AGE_MS : generatedAt.getTime() < changedAt && now.getTime() - changedAt > MAX_INPUT_AGE_MS;
  if (age < 0 || behind) throw new Error(`input is stale: generatedAt=${input.generatedAt} ageMs=${age}`);
  return input.sessions.filter((session) => session.channelId && session.threadId);
}

async function main() {
  const dryRun = process.env.SLACK_NOTION_DRY_RUN === "1";
  const missing = missingRequiredConfig({ dryRun });
  if (missing.length) throw new Error(`missing required configuration: ${missing.join(", ")}`);
  const now = new Date();
  let sessions, projectionError;
  try {
    sessions = validateInput(readJson(INPUT_PATH), now);
  } catch (error) {
    if (dryRun) throw error;
    projectionError = error;  // a close's entry does not read the projection, so it still runs
  }
  if (dryRun) {
    const discovered = process.env.SLACK_BOT_TOKEN ? await discoverSlackRoots() : null;
    process.stdout.write(`${JSON.stringify({
      event: "slack_notion_sync_validated",
      sessions: sessions.length,
      input: INPUT_PATH,
      channels: discovered?.channels ?? null,
      roots: discovered?.roots.length ?? null,
    })}\n`);
    return;
  }
  const state = readJson(STATE_PATH, { schemaVersion: 5, threads: {}, processedEvents: {}, processedCommands: {}, ambiguities: {}, migrationClaims: {}, migrationOwners: {}, lastFullSyncAt: null });
  state.threads ??= {};
  state.processedEvents ??= {};
  state.processedCommands ??= {};
  state.ambiguities ??= {};
  state.migrationClaims ??= {};
  state.migrationOwners ??= {};
  const migrationBaseline = MIGRATION_BASELINE_PATH
    ? readJson(MIGRATION_BASELINE_PATH, {schemaVersion: 1, statuses: {}, ambiguous: {}})
    : {schemaVersion: 1, statuses: {}, ambiguous: {}};
  const baselineStatuses = migrationBaseline?.statuses ?? {};
  const statusBots = MIGRATION_WRITEBACK ? await managedStatusBots() : [];
  const statusBotIds = new Set(statusBots.map(({userId}) => userId));
  const ensureChannelOption = await notionSelectOptionWriter("Channel");
  const ensureStatusOption = await notionSelectOptionWriter("Status");
  const totals = { created: 0, updated: 0, skipped: 0, failed: 0 };
  for (const command of pendingSealCommands(readText(COMMANDS_PATH), state, now)) {
    const threadKey = `${command.channelId}:${command.messageTs}`;
    let step;
    try {
      const item = await discoverSlackRoot(command.channelId, command.messageTs);
      if (!item) throw new Error("close target is not a Slack message root");
      const status = effectiveStatusForThread(threadKey, item.root, baselineStatuses, state.migrationClaims, HUMAN_STATUS_ACTORS, statusBotIds);
      const row = sealedRow(item, command, now.toISOString(), status);
      await ensureChannelOption(row.channel);
      await ensureStatusOption(row.status);
      const {action, pageId} = await upsertRow(row, await existingNotionRow(threadKey), now.toISOString());
      totals[action] += 1;
      state.threads[threadKey] = {...state.threads[threadKey], fingerprint: rootFingerprint(item.channelName, item.root, status), projectedStatus: status};
      step = {pageId};
    } catch (error) {
      totals.failed += 1;
      step = {error: error.message};
      process.stderr.write(`${JSON.stringify({event: "slack_notion_seal_failed", threadKey, commandId: command.id, error: error.message})}\n`);
    }
    try {
      recordSealStep(command, step);
    } catch (error) {
      totals.failed += 1;
      process.stderr.write(`${JSON.stringify({event: "slack_notion_seal_unrecorded", threadKey, commandId: command.id, error: String(error.stderr || error.message).trim()})}\n`);
    }
    state.processedCommands[command.id] = now.toISOString();
  }
  if (projectionError) {
    atomicJson(STATE_PATH, {...state, updatedAt: now.toISOString()});
    throw projectionError;
  }
  const fullSync = !state.lastFullSyncAt || now.getTime() - new Date(state.lastFullSyncAt).getTime() >= FULL_SYNC_INTERVAL_MS;
  const sessionByThread = new Map(sessions.map((session) => [
    `${session.channelId}:${session.threadId}`,
    session,
  ]));
  let eventText = readText(EVENTS_PATH);
  let pendingEvents = pendingStatusEvents(eventText, state, now);
  for (let attempt = 0; attempt < 3 && !pendingEvents.length && hasUnprocessedStatusEvents(eventText, state); attempt += 1) {
    await new Promise((resolve) => setTimeout(resolve, EVENT_DEBOUNCE_MS));
    eventText = readText(EVENTS_PATH);
    pendingEvents = pendingStatusEvents(eventText, state, new Date());
  }
  // Status commands are applied one root at a time, here and between rows of a reconciliation, so a root
  // never waits for a scan. A human-owned root or an unmet `when` is settled without a write.
  const commanded = new Set();
  let commandsSeen = -1;
  const applyStatusCommands = async () => {
    const size = journalSizes();
    if (size === commandsSeen) return;
    commandsSeen = size;
    for (const {threadKey, command, ids} of latestStatusCommands(pendingStatusCommands(readText(COMMANDS_PATH), state, new Date()))) {
      const done = () => { for (const id of ids) state.processedCommands[id] = new Date().toISOString(); };
      commanded.add(threadKey);
      try {
        if (!MIGRATION_WRITEBACK) throw new Error("bot-owned status commands are disabled");
        const item = await discoverSlackRoot(command.channelId, command.messageTs);
        if (!item) throw new Error("status target is not a Slack message root");
        await repairThreadTitle(item, statusBots).catch(error => {
          console.error(JSON.stringify({event: "slack_title_repair_failed", threadKey, error: error.message}));
        });
        if (!statusCommandApplies(command, item.root, HUMAN_STATUS_ACTORS, statusBotIds)) {
          // A human status is never shown beside a bot's, even when the human's reaction event never arrived.
          if (statusesFromRoot(item.root).length) await writeManagedBotStatus(item.root, item.channelId, item.root.ts, null, statusBots);
          totals.skipped += 1;
          done();
          continue;
        }
        const managedStatusBot = await writeManagedBotStatus(item.root, item.channelId, item.root.ts, command.status, statusBots, command.requestedBy);
        if (command.status) {
          // The default mode rides along with a projected status and leaves at closed; its failure never fails the status.
          await writeManagedBotMode(item.root, item.channelId, item.root.ts, statusBots, HUMAN_STATUS_ACTORS, command.requestedBy, undefined, command.status).catch((error) => {
            process.stderr.write(`${JSON.stringify({event: "slack_notion_mode_failed", threadKey, error: error.message})}\n`);
          });
        }
        if (baselineStatuses[threadKey]) {
          state.migrationClaims[threadKey] = command.observedAt ?? now.toISOString();
          state.migrationOwners[threadKey] = "bot";
        }
        const row = buildRowFromRoot(item, sessionByThread.get(threadKey), now.toISOString(), command.observedAt ?? now.toISOString(), command.status);
        await ensureChannelOption(row.channel);
        await ensureStatusOption(row.status);
        const previous = await existingNotionRow(threadKey);
        const {action} = await upsertRow(row, previous, now.toISOString());
        totals[action] += 1;
        state.threads[threadKey] = {
          fingerprint: rootFingerprint(item.channelName, item.root, command.status),
          projectedStatus: command.status,
          ...(managedStatusBot ? {managedStatusBot} : {}),
        };
        done();
      } catch (error) {
        totals.failed += 1;
        // A target that can never be written is settled, not retried for a week.
        if (/disabled|not a Slack message root|channel_not_found|not_in_channel|is_archived|message_not_found/.test(error.message)) done();
        process.stderr.write(`${JSON.stringify({event: "slack_notion_command_failed", threadKey, commandId: command.id, error: error.message})}\n`);
      }
    }
  };
  await applyStatusCommands();
  if (pendingEvents.length) {
    for (const pending of pendingEvents) {
      try {
        const item = await discoverSlackRoot(pending.event.channelId, pending.event.messageTs);
        if (pending.event.kind === "mode") {
          // Mode only: no status claim, no Notion row, no change to the bot's status.
          if (item && MIGRATION_WRITEBACK) await writeManagedBotMode(item.root, item.channelId, item.root.ts, statusBots);
          for (const id of pending.ids) state.processedEvents[id] = now.toISOString();
          continue;
        }
        if (!item) throw new Error("reaction target is not a Slack message root");
        state.migrationClaims[pending.threadKey] = pending.event.observedAt ?? now.toISOString();
        state.migrationOwners[pending.threadKey] = "human";
        if (MIGRATION_WRITEBACK) {
          await writeManagedBotStatus(item.root, item.channelId, item.root.ts, null, statusBots);
          // The human's status decides the bot's mode too: gone at closed, back when the root reopens.
          await writeManagedBotMode(item.root, item.channelId, item.root.ts, statusBots, HUMAN_STATUS_ACTORS, null, undefined, humanClaimedStatus(item.root) ?? "").catch((error) => {
            process.stderr.write(`${JSON.stringify({event: "slack_notion_mode_failed", threadKey: pending.threadKey, error: error.message})}\n`);
          });
        }
        const statuses = statusesFromRoot(item.root);
        if (statuses.length > 1) {
          const fingerprint = statuses.join(",");
          if (state.ambiguities[pending.threadKey] !== fingerprint) {
            appendJsonLine(REVIEW_PATH, {at: now.toISOString(), threadKey: pending.threadKey, statuses});
            state.ambiguities[pending.threadKey] = fingerprint;
          }
        } else {
          delete state.ambiguities[pending.threadKey];
        }
        const statusObservedAt = isoFromSlackTs(pending.event.eventTs) ?? pending.event.observedAt ?? now.toISOString();
        const status = humanClaimedStatus(item.root);
        const row = buildRowFromRoot(item, sessionByThread.get(pending.threadKey), now.toISOString(), statusObservedAt, status);
        await ensureChannelOption(row.channel);
        await ensureStatusOption(row.status);
        const previous = await existingNotionRow(pending.threadKey);
        const {action} = await upsertRow(row, previous, now.toISOString());
        totals[action] += 1;
        state.threads[pending.threadKey] = {fingerprint: rootFingerprint(item.channelName, item.root, status), projectedStatus: status};
        for (const id of pending.ids) state.processedEvents[id] = now.toISOString();
      } catch (error) {
        totals.failed += 1;
        process.stderr.write(`${JSON.stringify({event: "slack_notion_event_failed", threadKey: pending.threadKey, error: error.message})}\n`);
      }
    }
  } else if (!commanded.size || fullSync) {
    // Reconciliation: at load with nothing queued, and after a command once the last full one has aged out.
    const existing = await existingNotionRows();
    const discovered = await discoverSlackRoots();
    for (const item of discovered.roots) {
      const threadKey = `${item.channelId}:${item.root.ts}`;
      await applyStatusCommands();
      if (commanded.has(threadKey)) continue;  // this scan's copy of the root predates the command
      const humanStatuses = statusesFromRoot(item.root);
      if (humanStatuses.length) {
        if (baselineStatuses[threadKey] && !state.migrationClaims[threadKey]) {
          state.migrationClaims[threadKey] = now.toISOString();
          state.migrationOwners[threadKey] = "human";
        }
        // Repairs a missed human reaction event: the bot's status leaves any root the human has claimed.
        if (MIGRATION_WRITEBACK) await writeManagedBotStatus(item.root, item.channelId, item.root.ts, null, statusBots);
      }
      const observed = state.threads[threadKey];
      const previous = existing.get(threadKey);
      const command = MIGRATION_WRITEBACK
        ? notionMigrationCommand(threadKey, previous?.status ?? null, observed, baselineStatuses, state.migrationClaims, state.migrationOwners, humanStatuses)
        : null;
      let status;
      let managedStatusBot = observed?.managedStatusBot ?? null;
      if (command) {
        managedStatusBot = await writeManagedBotStatus(item.root, item.channelId, item.root.ts, command.status, statusBots, managedStatusBot);
        state.migrationClaims[threadKey] = now.toISOString();
        state.migrationOwners[threadKey] = "notion";
        status = command.status;
      } else {
        status = effectiveStatusForThread(threadKey, item.root, baselineStatuses, state.migrationClaims, HUMAN_STATUS_ACTORS, statusBotIds);
      }
      const fingerprint = rootFingerprint(item.channelName, item.root, status);
      if (!fullSync && !command && existing.has(threadKey) && observed?.fingerprint === fingerprint) {
        state.threads[threadKey] = {...observed, projectedStatus: status};
        totals.skipped += 1;
        continue;
      }
      try {
        const row = buildRowFromRoot(item, sessionByThread.get(threadKey), now.toISOString(), now.toISOString(), status);
        await ensureChannelOption(row.channel);
        await ensureStatusOption(row.status);
        const {action} = await upsertRow(row, previous, now.toISOString());
        totals[action] += 1;
        state.threads[threadKey] = {fingerprint, projectedStatus: status, ...(managedStatusBot ? {managedStatusBot} : {})};
      } catch (error) {
        totals.failed += 1;
        delete state.threads[threadKey];
        process.stderr.write(`${JSON.stringify({ event: "slack_notion_thread_failed", threadKey, error: error.message })}\n`);
      }
      if (humanStatuses.length > 1) {
        const fingerprint = humanStatuses.join(",");
        if (state.ambiguities[threadKey] !== fingerprint) {
          appendJsonLine(REVIEW_PATH, {at: now.toISOString(), threadKey, statuses: humanStatuses});
          state.ambiguities[threadKey] = fingerprint;
        }
      } else {
        delete state.ambiguities[threadKey];
      }
    }
    if (fullSync) state.lastFullSyncAt = now.toISOString();
    totals.channels = discovered.channels;
    totals.roots = discovered.roots.length;
  }
  const processedEntries = Object.entries(state.processedEvents).sort((a, b) => String(b[1]).localeCompare(String(a[1]))).slice(0, 10_000);
  state.processedEvents = Object.fromEntries(processedEntries);
  const forgetBefore = new Date(now.getTime() - COMMAND_MAX_AGE_MS - 86_400_000).toISOString();
  state.processedCommands = Object.fromEntries(Object.entries(state.processedCommands).filter(([, at]) => String(at) > forgetBefore));
  state.updatedAt = now.toISOString();
  state.schemaVersion = 5;
  atomicJson(STATE_PATH, state);
  process.stdout.write(`${JSON.stringify({ event: "slack_notion_sync_completed", input: INPUT_PATH, mode: pendingEvents.length || commanded.size ? "targeted" : "reconciliation", targeted: pendingEvents.length + commanded.size, fullSync, ...totals })}\n`);
  if (totals.failed) process.exitCode = 1;
}

// Journals are append-only; launchd does not start a running job, so one that grew during a run earns another.
const journalSizes = () => [EVENTS_PATH, COMMANDS_PATH].map((file) => { try { return fs.statSync(file).size; } catch { return -1; } }).join();

if (isMainModule(import.meta.url, process.argv[1])) {
  (async () => {
    let seen;
    do {
      seen = journalSizes();
      await main();
    } while (journalSizes() !== seen);
  })().catch((error) => {
    process.stderr.write(`${JSON.stringify({ event: "slack_notion_sync_failed", error: error.message })}\n`);
    process.exitCode = 1;
  });
}
