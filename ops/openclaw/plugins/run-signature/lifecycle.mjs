import {slackRoute, slackRouteKey} from './slack-route.mjs';

// Run lifecycle is evidence in the ledger. `record` also queues the root status that follows from it;
// nothing here writes Slack. A thread's root stays working while any run in it is live, whichever agent
// started it, and settles when the last one ends. An agent's newer run replaces its own older one, so a
// run whose end never arrives holds the root only until that agent runs in the thread again or the
// gateway restarts (startup recovery); no agent's run ever replaces another agent's.
export class ThreadLifecycle {
  constructor({record, report, excluded = () => false}) {
    Object.assign(this, {record, report, excluded});
    this.runs = new Map(); // run key → running turn
    this.latest = new Map(); // conversation → latest admitted run or close
  }
  route(sessionKey) {
    const route = slackRoute({sessionKey});
    return route && !this.excluded(route.channel) ? route : undefined;
  }
  running(conversation) {
    return [...this.runs.values()].filter(turn => turn.conversation === conversation);
  }
  async start({sessionKey, runId}) {
    const route = this.route(sessionKey);
    if (!route || !runId) return;
    const conversation = slackRouteKey(route), key = `${conversation}:${runId}`;
    if (this.runs.has(key)) return;
    const turn = {key, route, conversation, runId, sessionKey, accountId: sessionKey.split(':')[1]};
    for (const older of this.running(conversation)) if (older.accountId === turn.accountId) this.runs.delete(older.key);
    this.runs.set(key, turn);
    this.latest.set(conversation, key);
    await this.settle(turn, 'working');
  }
  async end({sessionKey, runId}) {
    const route = this.route(sessionKey);
    if (!route || !runId) return;
    const turn = this.runs.get(`${slackRouteKey(route)}:${runId}`);
    if (!turn) return;
    this.runs.delete(turn.key);
    if (this.running(turn.conversation).length) return;
    await this.settle(turn, 'act');
  }
  async close({route, sessionKey, accountId, retry = false, summaries}) {
    if (!route || this.excluded(route.channel)) throw new Error('close_thread needs a Slack thread outside excluded channels');
    const conversation = slackRouteKey(route);
    const turn = {key: `${conversation}:close`, route, conversation, sessionKey, accountId, retry, summaries};
    for (const live of this.running(conversation)) this.runs.delete(live.key);
    this.latest.set(conversation, turn.key);
    await this.record({...turn, status: 'closed'});
    return this.report(turn);
  }
  async settle(turn, status) {
    if (this.latest.get(turn.conversation)?.endsWith(':close')) return;
    await this.record({...turn, status});
  }
}
