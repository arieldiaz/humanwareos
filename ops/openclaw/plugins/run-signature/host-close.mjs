import {
  formatCloseReport, loadPullRequests, measureSlackThread, recordSessionClose, slackMrkdwn,
} from "./close-report.mjs";
import {appendFile, mkdir} from "node:fs/promises";
import {join} from "node:path";
import {ThreadLifecycle} from "./lifecycle.mjs";
import {slackRoute, slackRouteKey} from "./slack-route.mjs";
import {createSessionCapture, exportSlackThread, runSessionRecords, sessionRecordId, sessionRecordsScript} from "./session-record.mjs";
import {STATUS, queueThreadStatus} from "./status-command.mjs";

const reply = (text, isError) => ({content: [{type: "text", text}], ...(isError ? {isError} : {})});
const message = error => String(error?.message ?? error);
// The close steps session_records.py records in close.json, in order, with the name the thread sees.
const STEPS = {capture: "session record", slackThread: "Slack export", summary: "summary files", ledger: "ledger event", post: "close report post", notion: "Notion entry"};

// Step f is the Notion projector's: it reads this journal, sets the root's bot-owned closed status (the owner
// asked for the close), writes the session's entry from the sealed folder, and records the page id in close.json.
// Its tokens stay with the projector.
async function queueNotionEntry(dataRoot, ...commands) {
  const path = join(dataRoot, "operations", "slack-notion-sync", "commands.jsonl");
  await mkdir(join(dataRoot, "operations", "slack-notion-sync"), {recursive: true, mode: 0o700});
  await appendFile(path, commands.map(command => `${JSON.stringify(command)}\n`).join(""), {mode: 0o600});
}

export function closeThreadTool(context, {lifecycle}) {
  if (context.messageChannel !== "slack" || !context.sessionKey) return;
  const accountId = context.agentAccountId ?? String(context.agentId ?? "").toLowerCase();
  const route = slackRoute({channel: context.nativeChannelId, threadId: context.deliveryContext?.threadId, sessionKey: context.sessionKey, origin: context.deliveryContext});
  if (!route) return;
  return {
    name: "close_thread",
    description: "Close this Slack thread. Call it only when the owner asks to close the thread, after finishing the other requested work, and never while a decision is open with the owner: ask, and close after the answer. You write the session's two summaries; the host records closure, seals the session record with them and posts the close report, which leads with your summary, at once. That report is your reply to the owner: end the turn with exactly NO_REPLY and touch no other state after calling it.",
    parameters: {type: "object", additionalProperties: false, required: ["summary", "technical"], properties: {
      summary: {type: "string", description: "Your whole answer to the owner in concise Markdown: what was asked, what was decided, what changed, what remains open, and who owns it. Use short paragraphs or bullets when they make the outcome easier to scan. Omit internal identifiers unless the decision turns on them."},
      technical: {type: "string", description: "For whoever picks this work up later, in Markdown: repositories, pull requests, files and services touched, the commands that mattered, the evidence read, and known gaps."},
      followUps: {type: "array", items: {type: "string"}, description: "Work still open after this close that needs no decision from the owner, one short item each. Omit when nothing is open."},
      retry: {type: "boolean", description: "Only to finish an earlier close whose report named a step that was not saved: runs just the missing or failed steps and keeps the summaries that close recorded."},
    }},
    // No sender check: OpenClaw hands external-harness runs senderIsOwner=false
    // unconditionally, so the owner's request as the agent understood it is the authority.
    async execute(_toolCallId, params) {
      const text = value => typeof value === "string" ? value.trim() : "";
      const summaries = {summary: text(params?.summary), technical: text(params?.technical),
        followUps: (Array.isArray(params?.followUps) ? params.followUps : []).map(text).filter(Boolean)};
      if (!summaries.summary || !summaries.technical) return reply("close_thread needs both summary and technical; nothing was closed.", true);
      let failed;
      try {
        context.assertInvocationCurrent?.();
        failed = await lifecycle.close({route, sessionKey: context.sessionKey, accountId, retry: params?.retry === true, summaries});
      } catch (error) {
        return reply(message(error), true);
      }
      const outcome = failed?.length ? `Closed, but these close steps failed: ${failed.join("; ")}.` : "Closed: the lifecycle record, session record and close report are done.";
      const lost = step => failed?.some(line => line.startsWith(step));
      // The report is the one post, and the reply, only when this call posted it. It names every failed step but
      // itself and the Notion queue that follows it; a retry answers "finish closing", which no report does.
      if (lost(STEPS.post) || lost("close sequence")) return reply(`${outcome} The close report did not post: put the complete answer to the owner's message in your final response, with one plain line about the failure.`);
      if (params?.retry === true || lost(STEPS.notion)) return reply(`${outcome} The thread does not say this: your final response is one plain line that does.`);
      return reply(`${outcome} The close report is your reply to the owner${failed?.length ? " and names the failure" : ""}: end the turn with exactly NO_REPLY, because anything else posts a second message.`);
    },
  };
}

const RESTING = ["act", "scheduled", "waiting"];
const SCHEDULER = Symbol.for("humanware.scheduler");

// The Slack thread a scheduled job wakes or posts into, if any.
export function wakeRoute(job) {
  return slackRoute({sessionKey: String(job?.sessionTarget ?? "").replace(/^session:/, "")})
    ?? slackRoute({sessionKey: job?.sessionKey})
    ?? slackRoute({channel: job?.delivery?.to, threadId: job?.delivery?.threadId});
}

export function registerHostClose(api, {
  isExcludedChannel, recordRunLifecycle, appendFaultJournal, resolveDataRoot, resolveSlackRuntimeModule, slackApi,
  interruptedRuns = async () => [],
  threadClosed = async () => false,
  records = (dataRoot, args, options = {}) => runSessionRecords(dataRoot, args, {...options, script: sessionRecordsScript(api.config)}),
}) {
  const tokenFor = async accountId => (await import(resolveSlackRuntimeModule("accounts"))).resolveSlackAccount({cfg: api.config, accountId})?.botToken;
  const dataRootFor = accountId => resolveDataRoot(api.config, api.pluginConfig, accountId);

  // Run end: the session's record is captured in the background. No timer, never blocks the run.
  const capture = createSessionCapture((session, dataRoot) => records(dataRoot, ["write", "--session", session]),
    (session, error) => appendFaultJournal({reason: `Session record ${session}: ${message(error)}`}));

  // The close sequence. Every step is idempotent and recorded in the session folder's close.json, a failed
  // step never stops the ones that do not need it, and a retry runs only the steps not yet ok.
  // Slack is fetched and posted here; session_records.py writes every file, the agent's two summaries included.
  async function sealThread(turn) {
    const {channel, threadId} = turn.route;
    const dataRoot = dataRootFor(turn.accountId);
    if (!dataRoot) throw new Error("the canonical Humanware data root is unavailable");
    const now = Date.now();
    let close = {closeId: turn.retry ? undefined : `${turn.conversation}:close:${now}`, closedAt: new Date(now).toISOString(), steps: {}}, folder, usage;
    const seal = async steps => {
      try {
        const sealed = JSON.parse(await records(dataRoot, ["seal", "--session", slackRouteKey(turn.route)],
          {input: JSON.stringify({closeId: close.closeId, closedAt: close.closedAt, retry: !close.closeId, summaries: turn.summaries, steps})}));
        ({close, folder} = sealed);
        usage ??= sealed.usage;  // the capture step returns the ledger usage the report prints
      } catch (error) {
        for (const name of Object.keys(steps)) close.steps[name] = {status: "failed", error: message(error)};
      }
    };
    const pending = name => close.steps[name]?.status !== "ok";
    await seal({capture: {}});
    if (!close.closeId) throw new Error(close.steps.capture?.error ?? "no earlier close to finish");

    let token, thread, slackError;
    if (["slackThread", "summary", "ledger", "post"].some(pending)) {
      try {
        token = await tokenFor(turn.accountId);
        if (!token) throw new Error(`No Slack token for ${turn.accountId}`);
        thread = await exportSlackThread({channel, threadId, latest: (Date.parse(close.closedAt) / 1000).toFixed(6), token, call: slackApi});
      } catch (error) { slackError = error; }
    }
    const stats = thread?.messages.length ? measureSlackThread(thread.messages) : undefined;
    // The words this close first recorded, so a retry repeats them; the agent's own when the record could not be read.
    const {summary, followUps} = close.summary ? close : turn.summaries ?? {};
    const report = formatCloseReport({summary, followUps, stats, usage, pullRequests: await loadPullRequests(stats?.pullRequests)});
    const files = {
      ...(pending("slackThread") ? {slackThread: thread ? {data: thread} : {error: message(slackError)}} : {}),
      ...(pending("summary") ? {summary: {text: report}} : {}),
    };
    if (Object.keys(files).length) await seal(files);

    const outcome = task => task.then(() => ({}), error => ({error: message(error)}));
    const done = {};
    if (pending("ledger")) done.ledger = await outcome(recordSessionClose({dataRoot, channel, thread: threadId, agent: turn.accountId,
      summary: summary || "Session closed", followUps, stats, usage, operationId: close.closeId, now: new Date(close.closedAt)}));
    if (pending("post")) {
      const post = text => token ? slackApi("chat.postMessage", token, {channel, thread_ts: threadId, text, unfurl_links: false})
        : Promise.reject(slackError ?? new Error("no Slack token"));
      const missing = Object.keys(STEPS).filter(name => name !== "post" && (done[name]?.error || close.steps[name]?.status === "failed"));
      const line = missing.length ? `\n- Not saved: ${missing.map(name => STEPS[name]).join(", ")}. Say "finish closing" to retry.` : "";
      done.post = await outcome(post(slackMrkdwn(report + line)).catch(async error => {
        await post(slackMrkdwn(`Session closed, but the close report could not be posted (${message(error)}).${line}`)).catch(() => {});
        throw error;
      }));
    }
    if (pending("notion")) {
      const target = {schemaVersion: 1, observedAt: new Date(now).toISOString(), channelId: channel, messageTs: threadId};
      const error = await outcome(queueNotionEntry(dataRoot,
        {...target, id: `status-command:${close.closeId}:${now}`, status: STATUS.closed, requestedBy: turn.accountId},
        {...target, id: `seal-command:${close.closeId}:${now}`, kind: "seal", session: slackRouteKey(turn.route), closeId: close.closeId, folder}));
      if (error.error) done.notion = error;
    }
    if (Object.keys(done).length) await seal(done);
    // The Notion entry lands after this returns, so only a failure to queue it counts here.
    return Object.keys(STEPS).filter(name => pending(name) && (name !== "notion" || close.steps.notion?.status === "failed"))
      .map(name => `${STEPS[name]} (${close.steps[name]?.error ?? "not run"})`);
  }

  // A run that ends with a wake pending for its thread leaves the thread resting, not with the human: on the calendar
  // for a wake at a fixed time, waiting for one a condition gates.
  // OpenClaw hands the scheduler to gateway hooks only, and the plugin instance that ends a run is not always
  // one that received them, so every instance in the process shares the newest handle. A run that ends
  // without one returns the thread to the human and journals the fault.
  const scheduler = (_event, ctx) => { if (ctx?.getCron) globalThis[SCHEDULER] = ctx.getCron; };
  const resting = async conversation => {
    try {
      const cron = globalThis[SCHEDULER]?.();
      if (!cron?.list) throw new Error("this process holds no scheduler handle");
      const jobs = await cron.list();
      const mine = jobs.filter(job => job.enabled !== false && slackRouteKey(wakeRoute(job)) === conversation);
      // A trigger script or a watcher (stream, event, on-exit) gates the wake on a condition; only a time has a next run.
      const gated = job => job.trigger?.script || (job.schedule?.kind && !["at", "every", "cron"].includes(job.schedule.kind));
      if (mine.some(gated)) return "waiting";
      if (mine.some(job => job.state?.nextRunAtMs > Date.now())) return "scheduled";
    } catch (error) {
      await appendFaultJournal({reason: `Scheduled status for ${conversation}: ${message(error)}`});
    }
    return "act";
  };

  const lifecycle = new ThreadLifecycle({
    excluded: isExcludedChannel,
    // The ledger record comes first; the root status follows from it. Closed is queued with the seal.
    record: async turn => {
      const dataRoot = dataRootFor(turn.accountId);
      // The close tool can be answered by another process, so the ledger, not this one's memory, says whether
      // the owner closed the thread during the run. A closed thread stays closed at that run's end and when that
      // run reports a start again; a run the ledger had not admitted before the close reopens it.
      if (turn.status !== "closed" && await threadClosed(dataRoot, turn.route.channel, turn.route.threadId,
        turn.status === "working" ? {admitted: turn.runId} : undefined)) return;
      await recordRunLifecycle({dataRoot, channel: turn.route.channel, threadId: turn.route.threadId, status: turn.status,
        agent: turn.accountId, sessionKey: turn.sessionKey, runId: turn.runId, recovery: turn.recovery});
      if (turn.status === "closed") return;
      await queueThreadStatus(dataRoot, {route: turn.route, requestedBy: turn.accountId, id: `${turn.key}:${turn.status}`,
        status: turn.status === "act" ? await resting(turn.conversation) : turn.status});
    },
    // Lifecycle is already recorded; what failed is journaled and returned so the agent can say so.
    report: async turn => {
      let failed;
      try { failed = await sealThread(turn); }
      catch (error) { failed = [`close sequence (${message(error)})`]; }
      if (failed.length) await appendFaultJournal({channel: turn.route.channel, rootTs: turn.route.threadId, reason: `Close steps failed: ${failed.join("; ")}`});
      return failed;
    },
  });

  const lifecycleHook = transition => async (event, ctx) => {
    // A manual /compact has no run: OpenClaw names its model call `<sessionId>:compaction:<id>`, and no agent_end follows.
    if (String(event.runId ?? ctx.runId).startsWith(`${event.sessionId ?? ctx.sessionId}:compaction:`)) return;
    try { await lifecycle[transition]({sessionKey: event.sessionKey ?? ctx.sessionKey, runId: event.runId ?? ctx.runId}); }
    catch (error) { await appendFaultJournal({runId: event.runId ?? ctx.runId, reason: `Lifecycle ${transition}: ${String(error)}`}); }
  };
  api.on("llm_input", lifecycleHook("start"));
  api.on("model_call_started", lifecycleHook("start"));
  api.on("agent_end", async (event, ctx) => {
    await lifecycleHook("end")(event, ctx);
    const sessionKey = event.sessionKey ?? ctx.sessionKey, dataRoot = sessionKey && dataRootFor(sessionKey.split(":")[1]);
    if (dataRoot) capture(sessionRecordId(sessionKey), dataRoot);
  });
  // A gateway that stopped mid-run never recorded the run's end. Whatever the ledger still shows working at
  // startup, and this process is not running, goes back to the human or to a pending wake.
  async function settleInterrupted() {
    const dataRoots = new Set([undefined, ...Object.keys(api.config?.channels?.slack?.accounts ?? {})].map(dataRootFor).filter(Boolean));
    for (const dataRoot of dataRoots) {
      for (const run of await interruptedRuns(dataRoot)) {
        const route = slackRoute({channel: run.channel, threadId: run.threadId}), conversation = slackRouteKey(route);
        if (!route || isExcludedChannel(route.channel) || lifecycle.running(conversation).length) continue;
        await lifecycle.record({key: `${conversation}:${run.runId}`, route, conversation, runId: run.runId,
          sessionKey: run.sessionKey, accountId: run.agent, status: "act", recovery: true});
      }
    }
  }
  api.on("gateway_start", scheduler);
  api.on("cron_reconciled", async (event, ctx) => {
    scheduler(event, ctx);
    if (event?.reason !== "startup") return;
    try { await settleInterrupted(); }
    catch (error) { await appendFaultJournal({reason: `Lifecycle startup settle: ${message(error)}`}); }
  });
  // A wake added or removed moves a resting thread among the human, the calendar and waiting. The write is
  // conditional, so a working, closed, owner-held or human-owned root is never touched: during a run the
  // projector drops it and the run's end decides.
  api.on("cron_changed", async (event, ctx) => {
    scheduler(event, ctx);
    if (!["added", "updated", "removed"].includes(event?.action)) return;
    const route = wakeRoute(event.job ?? event), conversation = slackRouteKey(route), agent = event.agentId ?? event.job?.agentId ?? null;
    if (!route || isExcludedChannel(route.channel)) return;
    try {
      const status = await resting(conversation);
      await queueThreadStatus(dataRootFor(agent ?? undefined), {route, status, when: RESTING.filter(name => name !== status),
        requestedBy: agent, id: `${conversation}:cron:${event.jobId}:${event.action}:${Date.now()}`});
    } catch (error) {
      await appendFaultJournal({reason: `Scheduled status for ${conversation}: ${message(error)}`});
    }
  });
  api.on("before_tool_call", (event) => {
    const params = event.params ?? {};
    const emoji = String(params.emoji ?? "").replaceAll(":", "");
    if (/(?:^|__)message$/.test(event.toolName) && params.action === "react" &&
        (!emoji || ["arrows_counterclockwise", "raised_hand", "hand", "calendar", "construction", "white_check_mark", "🔄", "✋", "🗓", "🗓️", "🚧", "✅"].includes(emoji)))
      return {block: true, blockReason: "Slack root status is written by the host from the run ledger; use set_thread_status for an explicit owner request"};
  });
  api.registerTool?.({contextVersion: 2, create: context => closeThreadTool(context, {lifecycle})}, {name: "close_thread"});
  return lifecycle;
}
