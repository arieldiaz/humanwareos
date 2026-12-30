#!/bin/bash
set -euo pipefail

# The deploy classifier and the two paths that leave the gateway running, driven through the real
# `activate` against a fake gateway: a gateway CLI that answers from files, and a readiness endpoint.
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
RUNTIME_SCRIPT="$ROOT/scripts/openclaw-runtime.sh"
JQ=$(command -v jq)
TEST_ROOT=$(mktemp -d)
trap '/bin/rm -rf "$TEST_ROOT"' EXIT
TEST_ROOT=$(CDPATH= cd -- "$TEST_ROOT" && pwd -P)
HOME="$TEST_ROOT/home"
RUNTIME_ROOT="$TEST_ROOT/runtime-root"
DATA="$TEST_ROOT/data"
CONTROL="$DATA/operations/control"
FRAMEWORK="$TEST_ROOT/framework"
INSTANCE="$TEST_ROOT/instance"
PACKAGE="$TEST_ROOT/package"
GATEWAY="$TEST_ROOT/gateway"
LIVE="$HOME/.openclaw/openclaw.json"
export HOME GATEWAY LIVE JQ
mkdir -p "$HOME/.openclaw" "$RUNTIME_ROOT/runtime" "$CONTROL/restart-approvals/pending" "$FRAMEWORK/.git" "$FRAMEWORK/scripts" "$INSTANCE/.git" "$PACKAGE" "$GATEWAY"
cp "$ROOT/scripts/runtime-restart-guard.sh" "$FRAMEWORK/scripts/"
: > "$FRAMEWORK/scripts/materialize-openclaw-workspaces.mjs"
"$JQ" '.active = false | .updatedBy = "Test Operator" | .reason = "test window"' "$ROOT/templates/data/operations/control/restart-freeze.json" > "$CONTROL/restart-freeze.json"
chmod 600 "$CONTROL/restart-freeze.json"
printf '{"id":"test-instance","openclaw":{"version":"2026.11.2","plugins":["@openclaw/slack@2026.11.2"]},"paths":{"dataRoot":"%s","runtimeRoot":"%s"}}\n' "$DATA" "$RUNTIME_ROOT" > "$INSTANCE/humanware.instance.json"
printf '{"version":"2026.11.2","openclaw":{"schemaVersions":{"state":1,"agent":1}}}\n' > "$PACKAGE/package.json"

# build NAME CODE [JQ_FILTER]: a build whose gateway config names gateway code CODE.
build() {
  local dir="$RUNTIME_ROOT/runtime/$1"
  mkdir -p "$dir/config/openclaw"
  printf '{"buildId":"%s","patchSet":"aaaa"}\n' "$1" > "$dir/manifest.json"
  cp "$INSTANCE/humanware.instance.json" "$dir/config/instance.json"
  "$JQ" -n --arg code "$RUNTIME_ROOT/gateway-code/$2" '{gateway: {port: 18789}, agents: {entries: {liv: {model: "a/b"}}}, secrets: {providers: {p: {source: "exec", command: ($code + "/runtime/secret-exec.sh"), trustedDirs: [$code + "/runtime"]}}}, plugins: {allow: ["run-signature"], load: {paths: [$code + "/plugins/run-signature", $code + "/plugins/voice-slack"]}}}' |
    "$JQ" "${3:-.}" > "$dir/config/openclaw/openclaw.json"
  echo "$dir"
}
# `set -e` ignores a failure inside an AND list or behind `!`, so every assertion here is its own command.
refute() { if "$@"; then echo "openclaw runtime live: unexpectedly true: $*" >&2; exit 1; fi; }
: > "$TEST_ROOT/no-migrations"
# The answer reaches its reader in one write: a reader that stops at its first match (grep -q, head -1)
# would otherwise close the pipe under the classifier's later lines and fail the pipeline.
classify() {
  "$RUNTIME_SCRIPT" path "$1" "$2" "${3:-$1/config/openclaw/openclaw.json}" "${4:-$PACKAGE}" 2026.11.2 "${5:-$TEST_ROOT/no-migrations}" > "$TEST_ROOT/classified"
  cat "$TEST_ROOT/classified"
}

OLD=$(build old code1)
SAME=$(build same code1)
PLUGIN=$(build plugin code2)
KEY=$(build key code1 '.agents.entries.liv.workspace = "/elsewhere"')
EMPTIED=$(build emptied code1 '.plugins.allow = []')
PATCHED=$(build patched code1); printf '{"buildId":"patched","patchSet":"bbbb"}\n' > "$PATCHED/manifest.json"
PACKAGES=$(build packages code1); "$JQ" '.openclaw.plugins += ["@openclaw/other@1"]' "$INSTANCE/humanware.instance.json" > "$PACKAGES/config/instance.json"
PLANS=$(build plans code1); "$JQ" '.openclaw.secretsPlans = ["openclaw/token-plan.json"]' "$INSTANCE/humanware.instance.json" > "$PLANS/config/instance.json"

# The classifier: identical config is a switch; a changed plugin or secret-helper location is a
# reload; any other difference, and anything it cannot prove, is a restart that names its reason.
[ "$(classify "$OLD" "$SAME" | head -1)" = switch ]
[ "$(classify "$OLD" "$PLUGIN" | head -1)" = reload ]
classify "$OLD" "$PLUGIN" | grep -Fqx 'config key plugins.load.paths.0 changes'
classify "$OLD" "$PLUGIN" | grep -Fqx 'config key secrets.providers.p.command changes'
RETAIN=$(build retain code1 '.attachments.ttlHours = 168')
[ "$(classify "$OLD" "$RETAIN" | head -1)" = reload ]
classify "$OLD" "$RETAIN" | grep -Fqx 'config key attachments.ttlHours changes'
THREADS=$(build threads code1 '.tools.sessions.allowThreadTargets = true')
[ "$(classify "$OLD" "$THREADS" | head -1)" = reload ]
classify "$OLD" "$THREADS" | grep -Fqx 'config key tools.sessions.allowThreadTargets changes'
# Model routing is live: a provider's model list, the catalog and allowlist, and an agent's selection.
MODELS=$(build models code1 '.models.providers.openai.models = [{id: "m2"}] | .agents.defaults.models["openai/m2"].agentRuntime.id = "codex" | .agents.defaults.modelPolicy.allow = ["openai/m2"] | .agents.entries.liv.model = {primary: "openai/m2", fallbacks: ["a/b"]} | .agents.entries.liv.models["openai/m2"].agentRuntime.id = "codex"')
[ "$(classify "$OLD" "$MODELS" | head -1)" = reload ]
for key in models.providers.openai.models.0.id agents.defaults.models.openai/m2.agentRuntime.id agents.defaults.modelPolicy.allow.0 agents.entries.liv.model.primary agents.entries.liv.model.fallbacks.0 agents.entries.liv.models.openai/m2.agentRuntime.id; do
  classify "$OLD" "$MODELS" | grep -Fqx "config key $key changes"
done
# Default and worker routing includes worker strings, structured selections and cleared fallbacks.
ROUTES=$(build routes code1 '.agents.defaults.model = {primary: "a/b", fallbacks: ["a/c"]} | .agents.entries.max.subagents = {model: "a/b", thinking: "low"}')
NEXT=$(build next code1 '.agents.defaults.model = {primary: "a/c", fallbacks: []} | .agents.entries.max.subagents = {model: {primary: "a/c", fallbacks: ["a/b"]}, thinking: "high"}')
[ "$(classify "$ROUTES" "$NEXT" | head -1)" = reload ]
for key in agents.defaults.model.primary agents.defaults.model.fallbacks agents.defaults.model.fallbacks.0 agents.entries.max.subagents.model agents.entries.max.subagents.model.primary agents.entries.max.subagents.model.fallbacks.0 agents.entries.max.subagents.thinking; do
  grep -Fqx "config key $key changes" "$TEST_ROOT/classified"
done
WORKER=$(build worker code1 '.agents.entries.liv.subagents.model = {primary: "a/b", fallbacks: []}')
[ "$(classify "$OLD" "$WORKER" | head -1)" = reload ]
# No broader model, default or worker settings, even alongside a live change.
for setting in 'defaults.model.extra = true' 'defaults.model.fallbacks.named = "a/c"' 'defaults.subagents.model = "a/b"' 'entries.max.subagents.allowAgents = ["liv"]' 'entries.max.subagents.model.extra = true'; do
  OTHER=$(build other code1 ".agents.defaults.model.primary = \"a/c\" | .agents.$setting")
  [ "$(classify "$OLD" "$OTHER" | head -1)" = restart ]
done
# The rest of a provider or an agent is not: its endpoint, or its workspace.
ENDPOINT=$(build endpoint code1 '.models.providers.openai.baseUrl = "https://example.invalid"')
[ "$(classify "$OLD" "$ENDPOINT" | head -1)" = restart ]
VISIBLE=$(build visible code1 '.tools.sessions.visibility = "self"')
[ "$(classify "$OLD" "$VISIBLE" | head -1)" = restart ]
[ "$(classify "$OLD" "$KEY" | head -1)" = restart ]
classify "$OLD" "$KEY" | grep -Fqx 'config key agents.entries.liv.workspace changes'
# A value emptied or removed is a change even though no scalar remains at that key.
classify "$OLD" "$EMPTIED" | grep -Fqx 'config key plugins.allow changes'
classify "$OLD" "$PATCHED" | grep -Fqx 'the OpenClaw patch set changed'
classify "$OLD" "$PACKAGES" | grep -Fqx 'the OpenClaw plugin packages changed'
# A secrets plan is applied only while the gateway is stopped, so declaring one restarts.
[ "$(classify "$OLD" "$PLANS" | head -1)" = restart ]
classify "$OLD" "$PLANS" | grep -Fqx 'the declared secrets plans changed'
classify "$TEST_ROOT/absent" "$SAME" "$OLD/config/openclaw/openclaw.json" | grep -Fqx 'there is no active build to compare with'
classify "$OLD" "$SAME" "$KEY/config/openclaw/openclaw.json" | grep -Fqx "the live gateway config is not the active build's"
mkdir "$TEST_ROOT/newer-package"; printf '{"version":"2026.12.7"}\n' > "$TEST_ROOT/newer-package/package.json"
classify "$OLD" "$SAME" "" "$TEST_ROOT/newer-package" | grep -Fqx 'OpenClaw 2026.12.7 is installed and 2026.11.2 is pinned'
printf 'state\t/db\t1\t2\n' > "$TEST_ROOT/pending-migration"
classify "$OLD" "$SAME" "" "" "$TEST_ROOT/pending-migration" | grep -Fqx 'a state database migration is pending'
# Only a new location for the same plugin in the same slot is proven live; an added, removed or
# reordered plugin restarts.
ADDED=$(build added code1 '.plugins.load.paths += ["/elsewhere/third-plugin"]')
SWAPPED=$(build swapped code2 '.plugins.load.paths |= reverse')
classify "$OLD" "$ADDED" | grep -Fqx 'config key plugins.load.paths.2 changes'
[ "$(classify "$OLD" "$ADDED" | head -1)" = restart ]
[ "$(classify "$OLD" "$SWAPPED" | head -1)" = restart ]
# The live file is compared by value: after a switch it keeps the bytes it was written with.
"$JQ" -S . "$OLD/config/openclaw/openclaw.json" > "$TEST_ROOT/reordered.json"
refute cmp -s "$TEST_ROOT/reordered.json" "$OLD/config/openclaw/openclaw.json"
[ "$(classify "$OLD" "$SAME" "$TEST_ROOT/reordered.json" | head -1)" = switch ]
printf 'not json\n' > "$TEST_ROOT/broken.json"
[ "$(classify "$OLD" "$SAME" "$TEST_ROOT/broken.json" | head -1)" = restart ]

# The fake gateway. Its config revision is the live file's checksum; it applies a revision at
# once unless $GATEWAY/hold exists. Its readiness reports the plugin phase in $GATEWAY/phase,
# and `draining` there is one `reloading` answer to an unapplied config followed by quiet, as a
# timed-out drain looks. With $GATEWAY/defers as well it never reports a phase but logs, once per
# unapplied revision, that it deferred the reload, as a gateway busy with in-flight work does.
# Every call is logged, so a test can prove the gateway was never stopped, suspended or restarted.
cat > "$TEST_ROOT/openclaw" <<'FAKE'
#!/bin/sh
echo "$*" >> "$GATEWAY/calls"
revision() { /usr/bin/cksum < "$LIVE" | /usr/bin/awk '{print $1}'; }
case "$1 $2" in
  "gateway status")
    [ ! -f "$GATEWAY/down" ] || exit 1
    printf '{"service":{"loaded":true,"runtime":{"pid":%s}},"port":{"port":18789,"status":"busy"},"rpc":{"ok":true}}\n' "$(cat "$GATEWAY/pid")" ;;
  "gateway call")
    case "$*" in
      *logs.tail*)
        size=$(wc -l < "$GATEWAY/log" | tr -d ' ')
        cursor=$(echo "$*" | sed -n 's/.*"cursor":\([0-9]*\).*/\1/p')
        printf '{"cursor":%s,"lines":%s}\n' "$size" "$(tail -n +$((${cursor:-$size} + 1)) "$GATEWAY/log" | "$JQ" -R . | "$JQ" -s -c .)"
        exit ;;
    esac
    [ -f "$GATEWAY/hold" ] || revision > "$GATEWAY/applied"
    if [ -f "$GATEWAY/defers" ] && [ "$(revision)" != "$(cat "$GATEWAY/applied")" ] && [ "$(cat "$GATEWAY/deferred" 2>/dev/null)" != "$(revision)" ]; then
      echo "config reload deferred: waiting for retained work; retrying automatically after admitted work and cleanup settle" >> "$GATEWAY/log"
      revision > "$GATEWAY/deferred"
    fi
    printf '{"configRevisionHash":"%s","appliedConfigHash":"%s"}\n' "$(revision)" "$(cat "$GATEWAY/applied")" ;;
  "gateway restart") rm -f "$GATEWAY/phase"; echo '{"ok":true}' ;;
  *) echo "unexpected gateway command: $*" >&2; exit 1 ;;
esac
FAKE
cat > "$TEST_ROOT/node" <<'FAKE'
#!/bin/sh
case "$1" in
  */openclaw.mjs) shift; exec "$(dirname "$0")/openclaw" "$@" ;;
  */materialize-openclaw-workspaces.mjs) echo "workspaces $2" >> "$GATEWAY/calls"; [ ! -f "$1.hook" ] || . "$1.hook" ;;
  *) exit 1 ;;
esac
FAKE
cat > "$TEST_ROOT/curl" <<'FAKE'
#!/bin/sh
phase=$(cat "$GATEWAY/phase" 2>/dev/null)
case "$phase" in
  draining) if [ "$(/usr/bin/cksum < "$LIVE" | /usr/bin/awk '{print $1}')" = "$(cat "$GATEWAY/applied")" ]; then phase=""; else rm "$GATEWAY/phase"; phase=reloading; fi ;;
  refuses-new) if cmp -s "$LIVE" "$GOOD"; then phase=""; else phase=failed; fi ;;
  breaks-on-new) if cmp -s "$LIVE" "$GOOD"; then phase=""; else echo failed > "$GATEWAY/phase"; phase=failed; fi ;;
esac
uptime=$(cat "$GATEWAY/uptime" 2>/dev/null || echo 1000)
if [ -n "$phase" ]; then printf '{"ready":false,"uptimeMs":%s,"pluginReload":{"phase":"%s","pluginIds":["run-signature"]}}\n' "$uptime" "$phase"; else printf '{"ready":true,"uptimeMs":%s}\n' "$uptime"; fi
FAKE
chmod +x "$TEST_ROOT/openclaw" "$TEST_ROOT/node" "$TEST_ROOT/curl"
/bin/sleep 300 &
GATEWAY_PID=$!
trap 'kill "$GATEWAY_PID" 2>/dev/null || true; wait "$GATEWAY_PID" 2>/dev/null || true; /bin/rm -rf "$TEST_ROOT"' EXIT
echo "$GATEWAY_PID" > "$GATEWAY/pid"
: > "$GATEWAY/log"

# deploy BUILD: activate BUILD over whatever is current, with a fresh single-use approval.
RUN=0
deploy() {
  RUN=$((RUN + 1))
  local transaction="$DATA/operations/deploy-transactions/openclaw-run$RUN" approval="$CONTROL/restart-approvals/pending/run$RUN.json"
  mkdir -p "$transaction/staged/node_modules/openclaw"
  cp "$PACKAGE/package.json" "$transaction/staged/node_modules/openclaw/"
  : > "$transaction/staged/node_modules/openclaw/openclaw.mjs"
  "$JQ" -n --arg framework "$FRAMEWORK" --arg instance "$INSTANCE" --arg runtime "$1" --arg transaction "$transaction" \
    '{schemaVersion: 1, framework: $framework, instance: $instance, runtime: $runtime, transaction: $transaction, version: "2026.11.2"}' > "$transaction/prepared.json"
  "$JQ" -n --arg id "run$RUN" --argjson allowRestart "${ALLOW_RESTART:-false}" --arg approvedAt "$(/bin/date -u -v-1M +%Y-%m-%dT%H:%M:%SZ)" --arg expiresAt "$(/bin/date -u -v+10M +%Y-%m-%dT%H:%M:%SZ)" \
    '{schemaVersion: 1, approvalId: $id, decision: "approve", action: "gateway-restart", instanceId: "test-instance", approvedBy: "Test Operator", approvedAt: $approvedAt, expiresAt: $expiresAt, reason: "test", allowActiveSessions: false, allowRestart: $allowRestart, provenance: {initiatingSession: "s", initiatingThread: "t", pullRequest: "https://example.invalid/pull/1"}}' > "$approval"
  chmod 600 "$approval"
  REPORT="$transaction/activation"
  : > "$GATEWAY/calls"
  NODE_BIN="$TEST_ROOT/node" OPENCLAW_BIN="$TEST_ROOT/openclaw" OPENCLAW_PACKAGE_ROOT="$PACKAGE" CURL="$TEST_ROOT/curl" \
    LIVE_SETTLE_SECONDS=3 LIVE_REFUSAL_SECONDS=2 LIVE_SETTLE_INTERVAL=1 "$RUNTIME_SCRIPT" activate "$transaction/prepared.json" "$approval" > "$TEST_ROOT/out" 2> "$TEST_ROOT/err"
}
untouched_gateway() { refute grep -Eq '^gateway (stop|suspend|resume|install|start|restart)' "$GATEWAY/calls"; }

ln -s "$OLD" "$RUNTIME_ROOT/current"
cp "$OLD/config/openclaw/openclaw.json" "$LIVE"

# Switch only: `current` moves and the workspaces are projected; the live config file is not even
# rewritten, and no command reaches the gateway beyond reading its status.
touch -t 202601010000 "$LIVE"
deploy "$SAME"
[ "$(readlink "$RUNTIME_ROOT/current")" = "$SAME" ]
[ "$(date -r "$LIVE" +%Y%m%d%H%M)" = 202601010000 ]
cmp -s "$LIVE" "$OLD/config/openclaw/openclaw.json"
untouched_gateway
refute grep -q '^gateway call' "$GATEWAY/calls"
grep -q '^workspaces apply' "$GATEWAY/calls"
grep -q '^Deploy complete: path=switch gateway=same pid='"$GATEWAY_PID"' ' "$TEST_ROOT/out"
"$JQ" -e --argjson pid "$GATEWAY_PID" '.path == "switch" and .gateway == "same" and .plugins == "untouched" and .gatewayBefore == .gatewayAfter and .gatewayAfter.pid == $pid and (.gatewayAfter.started | length > 0) and .gatewayAfter.uptimeMs == 1000' "$REPORT/result.json" >/dev/null
"$JQ" -e '.activeSessionCount == 0' "$REPORT/restart-approval.json" >/dev/null

# Reload: the candidate config replaces the live one and the gateway takes it up while running.
deploy "$PLUGIN"
[ "$(readlink "$RUNTIME_ROOT/current")" = "$PLUGIN" ]
cmp -s "$LIVE" "$PLUGIN/config/openclaw/openclaw.json"
untouched_gateway
grep -q '^Deploy complete: path=reload gateway=same .* plugins=applied ' "$TEST_ROOT/out"
"$JQ" -e '.path == "reload" and .plugins == "applied" and (.why | index("config key plugins.load.paths.0 changes") != null)' "$REPORT/result.json" >/dev/null

# Reload while runs are in flight: the gateway drains, gives up, and keeps the old plugins until
# they finish. The deploy completes, says the replacement is pending, and leaves the new config
# for the gateway to apply.
touch "$GATEWAY/hold"
echo draining > "$GATEWAY/phase"
deploy "$OLD"
cmp -s "$LIVE" "$OLD/config/openclaw/openclaw.json"
untouched_gateway
grep -q '^Plugin replacement is pending' "$TEST_ROOT/out"
"$JQ" -e '.path == "reload" and .plugins == "pending" and .gateway == "same"' "$REPORT/result.json" >/dev/null

# A second reload while that one is still pending: the gateway does not drain again, so quiet is
# not refusal. It is pending too, and nothing restarts the gateway under the waiting runs.
LATER=$(build later code3)
deploy "$LATER"
cmp -s "$LIVE" "$LATER/config/openclaw/openclaw.json"
untouched_gateway
"$JQ" -e '.path == "reload" and .plugins == "pending" and .gateway == "same"' "$REPORT/result.json" >/dev/null
# The runs finish and the gateway applies it.
rm "$GATEWAY/hold"
"$TEST_ROOT/openclaw" gateway call config.get --json >/dev/null
deploy "$OLD"
"$JQ" -e '.plugins == "applied"' "$REPORT/result.json" >/dev/null

# A gateway busy with in-flight work defers the replacement at once: it never reports a plugin
# phase, but it says so in its log, keeps the old plugins, and applies the new ones when the work
# finishes. That is pending too, not a refusal, and the new config stays for it to apply.
touch "$GATEWAY/hold" "$GATEWAY/defers"
deploy "$PLUGIN"
cmp -s "$LIVE" "$PLUGIN/config/openclaw/openclaw.json"
untouched_gateway
grep -q '^Plugin replacement is pending' "$TEST_ROOT/out"
"$JQ" -e '.path == "reload" and .plugins == "pending" and .gateway == "same"' "$REPORT/result.json" >/dev/null
grep -q 'config reload deferred' "$GATEWAY/log"
rm "$GATEWAY/hold" "$GATEWAY/defers"
"$TEST_ROOT/openclaw" gateway call config.get --json >/dev/null
deploy "$OLD"
"$JQ" -e '.plugins == "applied"' "$REPORT/result.json" >/dev/null

# A gateway that keeps the old plugins without ever draining has refused the new ones: that is a
# failed deploy, not a pending one. The previous config, build and workspaces come back, and
# because the gateway follows the restored config it is not restarted.
refused() {
  if deploy "$PLUGIN"; then echo "a refused plugin replacement was reported as a completed deploy" >&2; exit 1; fi
  [ "$(readlink "$RUNTIME_ROOT/current")" = "$OLD" ]
  cmp -s "$LIVE" "$OLD/config/openclaw/openclaw.json"
  grep -q '^workspaces restore' "$GATEWAY/calls"
  grep -q 'previous build, config and workspaces were restored' "$TEST_ROOT/err"
  [ ! -e "$REPORT/result.json" ]
}
# An earlier deferral in its log, from before this deploy wrote the config, does not excuse it.
grep -q 'config reload deferred' "$GATEWAY/log"
touch "$GATEWAY/hold"
refused
untouched_gateway
grep -q 'did not take up the new build' "$TEST_ROOT/err"
rm "$GATEWAY/hold"

# The same when it reports a plugin it could not replace, recovering once the config is restored.
export GOOD="$OLD/config/openclaw/openclaw.json"
echo refuses-new > "$GATEWAY/phase"
refused
untouched_gateway
grep -q 'could not replace a plugin' "$TEST_ROOT/err"

# Only a gateway that stays broken on the restored config is restarted, on the previous build,
# and the restart is checked.
echo breaks-on-new > "$GATEWAY/phase"
refused
grep -q '^gateway restart' "$GATEWAY/calls"
grep -q 'restarting it on the previous build' "$TEST_ROOT/err"
[ "$(tail -1 "$GATEWAY/calls")" = "gateway status --require-rpc --json" ]
refute grep -q 'left the gateway down' "$TEST_ROOT/err"

# A gateway already reporting a plugin it could not replace is not deployed onto live: it needs a
# restart, which this approval does not allow.
echo failed > "$GATEWAY/phase"
if deploy "$SAME"; then echo "a failed gateway took a live deploy" >&2; exit 1; fi
grep -Fqx 'the gateway reports a plugin it could not replace' "$REPORT/path"
grep -q 'does not allow one' "$TEST_ROOT/err"
untouched_gateway
rm "$GATEWAY/phase"

# A gateway whose uptime went backwards restarted inside its own process: the report says so.
echo 5000 > "$GATEWAY/uptime"
cat > "$FRAMEWORK/scripts/materialize-openclaw-workspaces.mjs.hook" <<HOOK
echo 10 > "$GATEWAY/uptime"
HOOK
deploy "$SAME"
grep -q '^Deploy complete: path=switch gateway=restarted-unexpectedly ' "$TEST_ROOT/out"
"$JQ" -e '.gateway == "restarted-unexpectedly"' "$REPORT/result.json" >/dev/null
rm "$FRAMEWORK/scripts/materialize-openclaw-workspaces.mjs.hook" "$GATEWAY/uptime"
ln -sfn "$OLD" "$RUNTIME_ROOT/current"

# Anything else needs a restart, and a restart needs an approval that allows one: without it the
# deploy is refused before the gateway is drained or anything changes, and says why.
if deploy "$KEY"; then echo "a restart-only change deployed without a restart" >&2; exit 1; fi
grep -Fqx 'config key agents.entries.liv.workspace changes' "$REPORT/path"
grep -q 'needs a gateway restart (config key agents.entries.liv.workspace changes) and its approval does not allow one' "$TEST_ROOT/err"
untouched_gateway
[ "$(readlink "$RUNTIME_ROOT/current")" = "$OLD" ]
[ -f "$CONTROL/restart-approvals/pending/run$RUN.json" ]
# With that allowance it takes the restart path, which drains the gateway first (the fake refuses it).
ALLOW_RESTART=true
if deploy "$KEY"; then echo "the fake gateway unexpectedly completed a restart" >&2; exit 1; fi
grep -q '^gateway suspend' "$GATEWAY/calls"
[ "$(readlink "$RUNTIME_ROOT/current")" = "$OLD" ]

# Prune keeps gateway code a remaining build or the live config names, and anything younger than a
# day that a build in progress may be about to name; it removes the rest, abandoned staging included.
mkdir -p "$RUNTIME_ROOT/gateway-code/code1" "$RUNTIME_ROOT/gateway-code/code2" "$RUNTIME_ROOT/gateway-code/orphan" "$RUNTIME_ROOT/gateway-code/.stage.old" "$RUNTIME_ROOT/gateway-code/young" "$RUNTIME_ROOT/gateway-code/.stage.young"
touch -t 202601010000 "$RUNTIME_ROOT/gateway-code/code1" "$RUNTIME_ROOT/gateway-code/code2" "$RUNTIME_ROOT/gateway-code/orphan" "$RUNTIME_ROOT/gateway-code/.stage.old"
printf '#!/bin/sh\necho "PID Status Label"\n' > "$TEST_ROOT/launchctl"; chmod +x "$TEST_ROOT/launchctl"
LAUNCHCTL="$TEST_ROOT/launchctl" "$RUNTIME_SCRIPT" prune "$RUNTIME_ROOT" "$DATA" 20
[ -d "$RUNTIME_ROOT/gateway-code/code1" ]
[ -d "$RUNTIME_ROOT/gateway-code/code2" ]
[ -d "$RUNTIME_ROOT/gateway-code/young" ]
[ -d "$RUNTIME_ROOT/gateway-code/.stage.young" ]
[ ! -e "$RUNTIME_ROOT/gateway-code/orphan" ]
[ ! -e "$RUNTIME_ROOT/gateway-code/.stage.old" ]

echo "openclaw runtime live: OK"
