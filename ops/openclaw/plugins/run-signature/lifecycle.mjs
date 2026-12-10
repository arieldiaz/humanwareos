import {slackRoute, slackRouteKey} from './slack-route.mjs';

// Run lifecycle is evidence in the ledger. `record` also queues the root status that follows from it;
// nothing here writes Slack.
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
    await this.settle(turn, 'act');
  }
  // The owner asked for a status by hand during this run: the run's end leaves the root alone.
  keep(sessionKey) {
    const route = this.route(sessionKey);
    for (const turn of route ? this.running(slackRouteKey(route)) : []) turn.kept = true;
  }
  async close({route, sessionKey, accountId, retry = false, summaries}) {
    if (!route || this.excluded(route.channel)) throw new Error('close_thread needs a Slack thread outside excluded channels');
    const conversation = slackRouteKey(route);
    const turn = {key: `${conversation}:close`, route, conversation, sessionKey, accountId, retry, summaries};
    this.latest.set(conversation, turn.key);
    await this.record({...turn, status: 'closed'});
    return this.report(turn);
  }
  async settle(turn, status) {
    if (this.latest.get(turn.conversation) !== turn.key) return;
    await this.record({...turn, status});
  }
}
