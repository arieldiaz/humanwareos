#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
JQ=$(command -v jq)
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/humanware-runtime-test.XXXXXX")
trap 'rm -rf "$TEST_ROOT"' EXIT HUP INT TERM

FRAMEWORK="$TEST_ROOT/framework"
INSTANCE="$TEST_ROOT/instance"
DATA="$TEST_ROOT/data"
RUNTIME="$TEST_ROOT/runtime"
WORKTREES="$TEST_ROOT/worktrees"

mkdir -p "$FRAMEWORK"
rsync -a --exclude=.git "$ROOT/" "$FRAMEWORK/"
git -C "$FRAMEWORK" init -b main >/dev/null
git -C "$FRAMEWORK" config user.name "Humanware Test"
git -C "$FRAMEWORK" config user.email "test@humanware.invalid"
git -C "$FRAMEWORK" add .
git -C "$FRAMEWORK" commit -m "test framework" >/dev/null

"$FRAMEWORK/install.sh" "$INSTANCE" \
  --framework-dir "$FRAMEWORK" \
  --data-root "$DATA" \
  --runtime-root "$RUNTIME" \
  --worktree-root "$WORKTREES" \
  --instance-id test-instance \
  --name "Test Instance" >/dev/null

[ -L "$RUNTIME/current" ]
[ -f "$RUNTIME/current/manifest.json" ]
[ -x "$RUNTIME/current/framework/scripts/runtime-restart-guard.sh" ]
[ -x "$RUNTIME/current/framework/scripts/apply-openclaw-patches.sh" ]
[ -x "$RUNTIME/current/framework/ops/openclaw/runtime/secret-exec.sh" ]
[ -f "$RUNTIME/current/framework/ops/openclaw/plugins/run-signature/slack-spin-out.mjs" ]
[ -f "$RUNTIME/current/framework/scripts/openclaw-agent-entries.mjs" ]
[ -f "$RUNTIME/current/config/openclaw/openclaw.json" ]
[ -f "$RUNTIME/current/framework/ops/openclaw/patches/slack-plugin-root.mjs" ]
[ -f "$RUNTIME/current/framework/ops/openclaw/patches/slack-rich-text/markdown-to-rich-text.mjs" ]
[ -f "$RUNTIME/current/surface/activity/index.html" ]
[ -f "$RUNTIME/current/surface/sessions/index.html" ]
[ -e "$RUNTIME/current/framework/ops/session-console" ]
[ -e "$RUNTIME/current/framework/ops/email-intake" ]
[ -f "$RUNTIME/current/framework/ops/artifacts/artifact_manager.py" ]
[ -d "$RUNTIME/current/framework/services" ]
[ ! -e "$RUNTIME/current/framework/services/agent-email/node_modules" ]
[ -f "$RUNTIME/current/surface/artifacts/artifact-shell.js" ]
[ ! -e "$RUNTIME/current/config/services" ]
[ ! -e "$RUNTIME/current/config/ops" ]
[ "$(grep -c 'fileURLToPath(import.meta.url)' "$RUNTIME/current/framework/ops/openclaw/patches/patch-2026.12.9-slack-rich-text.mjs")" -eq 1 ]
[ -f "$DATA/artifacts/manifests/data-plane.json" ]
[ -f "$DATA/operations/control/restart-freeze.json" ]
[ "$("$JQ" -r '.active' "$DATA/operations/control/restart-freeze.json")" = "true" ]
[ -d "$DATA/evidence/imports" ]
[ "$(find "$DATA" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ')" = "artifacts current evidence generated operations working " ]
"$JQ" -e '.mutableStateIncluded == false and .dataRoot == $root' --arg root "$DATA" "$RUNTIME/current/manifest.json" >/dev/null
"$FRAMEWORK/scripts/validate-instance.sh" "$FRAMEWORK" "$INSTANCE" >/dev/null

# Local-server files retain their stable runtime paths. Legacy OpenClaw service
# wrappers and instance deployment scripts do not enter the runtime.
mkdir -p "$INSTANCE/services/runtime-fixture" "$INSTANCE/services/openclaw" "$INSTANCE/ops"
printf '%s\n' 'local server config' > "$INSTANCE/services/runtime-fixture/config"
printf '%s\n' 'must not enter the runtime' > "$INSTANCE/services/openclaw/gateway-launch.sh"
printf '%s\n' '{"enabled":true}' > "$INSTANCE/services/openclaw.json"
printf '%s\n' 'must not enter the runtime' > "$INSTANCE/ops/deploy.sh"
mkdir -p "$INSTANCE/skills/house-style"
printf '%s\n' 'instance procedure' > "$INSTANCE/skills/house-style/SKILL.md"
DEPENDENCY_OUTPUT=$("$FRAMEWORK/scripts/build-runtime.sh" "$FRAMEWORK" "$INSTANCE")
DEPENDENCY_BUILD=$(printf '%s\n' "$DEPENDENCY_OUTPUT" | sed -n 's/^build-runtime: built //p')
[ -d "$DEPENDENCY_BUILD" ]
[ -f "$DEPENDENCY_BUILD/config/services/runtime-fixture/config" ]
# The runtime's one skill directory holds the framework's skills and the instance's.
[ -f "$DEPENDENCY_BUILD/instructions/skills/review/SKILL.md" ]
[ "$(cat "$DEPENDENCY_BUILD/instructions/skills/house-style/SKILL.md")" = "instance procedure" ]
[ ! -e "$DEPENDENCY_BUILD/config/services/openclaw" ]
[ ! -e "$DEPENDENCY_BUILD/config/services/openclaw.json" ]
[ ! -e "$DEPENDENCY_BUILD/config/ops" ]
# Every module an ops program imports from ops/lib must ship with it, so a build never
# starts a job that fails on import (the 2026-11-25 session page outage).
for lib in "$FRAMEWORK"/ops/lib/*.py; do [ -f "$DEPENDENCY_BUILD/framework/ops/lib/$(basename "$lib")" ]; done
[ -f "$DEPENDENCY_BUILD/framework/ops/session-records/session_records.py" ]
[ -f "$DEPENDENCY_BUILD/framework/ops/journal/journal.py" ]
[ -f "$DEPENDENCY_BUILD/framework/ops/photos/photos.py" ]
# The dashboard job imports ../health, so both ship.
[ -f "$DEPENDENCY_BUILD/framework/ops/dashboard/dashboard.py" ]
[ -f "$DEPENDENCY_BUILD/framework/ops/health/health.py" ]
# Capture intake hands an Apple Health document to ops/health/apple_health.py in the runtime copy, which imports oauth.py's state writer.
[ -f "$DEPENDENCY_BUILD/framework/ops/health/apple_health.py" ]
[ -f "$DEPENDENCY_BUILD/framework/ops/health/oauth.py" ]
# The Withings connect page is a kept-running service started from the runtime copy, in a service directory so a deploy restarts it when it changes; it imports oauth.py, health.py and withings.py from ops/health.
[ -f "$DEPENDENCY_BUILD/framework/services/withings/withings_connect.py" ]
[ ! -e "$DEPENDENCY_BUILD/framework/ops/health/withings_connect.py" ]
[ -f "$DEPENDENCY_BUILD/framework/ops/health/withings.py" ]
# The instance installer builds its signed service app and renders its jobs from the runtime copy.
[ -x "$DEPENDENCY_BUILD/framework/surfaces/macos/service-app/build.sh" ]
[ -f "$DEPENDENCY_BUILD/framework/surfaces/macos/service-app/launcher.c" ]
[ -x "$DEPENDENCY_BUILD/framework/surfaces/macos/service-app/render-jobs.py" ]

# The gateway loads its plugins and secret helper from a directory named by their content, so two
# builds of the same gateway code render the same config and a deploy between them never touches
# the gateway; changed plugin code gets a new directory, and with it a changed config.
GATEWAY_CODE="$RUNTIME/gateway-code/$("$JQ" -r .gatewayCode "$DEPENDENCY_BUILD/manifest.json")"
[ -x "$GATEWAY_CODE/runtime/secret-exec.sh" ]
[ "$("$JQ" -r '.plugins.load.paths | map(split("/gateway-code/")[1]) | join(" ")' "$DEPENDENCY_BUILD/config/openclaw/openclaw.json")" = "$(basename "$GATEWAY_CODE")/plugins/run-signature $(basename "$GATEWAY_CODE")/plugins/voice-slack" ]
for path in $("$JQ" -r '.plugins.load.paths[]' "$DEPENDENCY_BUILD/config/openclaw/openclaw.json"); do [ -f "$path/openclaw.plugin.json" ]; done
cmp -s "$RUNTIME/current/config/openclaw/openclaw.json" "$DEPENDENCY_BUILD/config/openclaw/openclaw.json"
# It carries no tests and no symlinks, and no plugin imports from outside its own (flat) directory:
# the gateway cannot restore a plugin that does after a failed live reload.
[ -z "$(find "$GATEWAY_CODE" -name '*.test*' -o -type l)" ]
if grep -rnE "(from|import\() *['\"]\.\./" "$GATEWAY_CODE/plugins"; then
  printf '%s\n' "runtime-boundaries: a gateway plugin imports from outside its own directory" >&2
  exit 1
fi
# The session writer the plugin starts is the active build's, reached from its configured load path.
[ -f "$GATEWAY_CODE/plugins/run-signature/../../../../current/framework/ops/session-records/session_records.py" ]
printf '%s\n' '// changed' >> "$FRAMEWORK/ops/openclaw/plugins/run-signature/strip-core.mjs"
git -C "$FRAMEWORK" commit -qam "changed plugin"
sleep 1
CHANGED_OUTPUT=$("$FRAMEWORK/scripts/build-runtime.sh" "$FRAMEWORK" "$INSTANCE")
CHANGED_BUILD=$(printf '%s\n' "$CHANGED_OUTPUT" | sed -n 's/^build-runtime: built //p')
[ -d "$CHANGED_BUILD" ]
CHANGED_CODE=$("$JQ" -er .gatewayCode "$CHANGED_BUILD/manifest.json")
[ "$CHANGED_CODE" != "$(basename "$GATEWAY_CODE")" ]
[ -d "$RUNTIME/gateway-code/$CHANGED_CODE" ]
[ -d "$GATEWAY_CODE" ]
if cmp -s "$CHANGED_BUILD/config/openclaw/openclaw.json" "$DEPENDENCY_BUILD/config/openclaw/openclaw.json"; then
  printf '%s\n' "runtime-boundaries: changed plugin code did not change the rendered config" >&2
  exit 1
fi
git -C "$FRAMEWORK" reset -q --hard HEAD~1

# Activation reloads Caddy with the activated Caddyfile and reports reload failure.
mkdir -p "$INSTANCE/services/caddy"
printf '%s\n' ':80' > "$INSTANCE/services/caddy/Caddyfile"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "%s"\nexit "${STUB_EXIT:-0}"\n' "$TEST_ROOT/caddy-args" > "$TEST_ROOT/caddy"
chmod +x "$TEST_ROOT/caddy"
CADDY="$TEST_ROOT/caddy" "$FRAMEWORK/scripts/build-runtime.sh" "$FRAMEWORK" "$INSTANCE" --activate >/dev/null 2>&1
[ "$(cat "$TEST_ROOT/caddy-args")" = "reload --config $RUNTIME/current/config/services/caddy/Caddyfile --adapter caddyfile" ]
sleep 1
if STUB_EXIT=1 CADDY="$TEST_ROOT/caddy" "$FRAMEWORK/scripts/build-runtime.sh" "$FRAMEWORK" "$INSTANCE" --activate >/dev/null 2>"$TEST_ROOT/reload-err"; then
  printf '%s\n' "runtime-boundaries: Caddy reload failure was not reported" >&2
  exit 1
fi
grep -q 'Caddy reload failed' "$TEST_ROOT/reload-err"
rm -r "$INSTANCE/services/caddy"

# Route declarations cannot make either trace feed public.
cp "$INSTANCE/surfaces/domain.json" "$TEST_ROOT/domain.json"
"$JQ" '(.routes[] | select(.id == "activity").visibility) = "public"' "$TEST_ROOT/domain.json" > "$INSTANCE/surfaces/domain.json"
if "$FRAMEWORK/scripts/validate-instance.sh" "$FRAMEWORK" "$INSTANCE" >/dev/null 2>&1; then
  printf '%s\n' "runtime-boundaries: public activity was not rejected" >&2
  exit 1
fi
cp "$TEST_ROOT/domain.json" "$INSTANCE/surfaces/domain.json"

mkdir -p "$INSTANCE/skills/review"
printf '%s\n' 'shadow' > "$INSTANCE/skills/review/SKILL.md"
if "$FRAMEWORK/scripts/validate-instance.sh" "$FRAMEWORK" "$INSTANCE" >/dev/null 2>&1; then
  printf '%s\n' "runtime-boundaries: an instance skill reusing a framework name was not rejected" >&2
  exit 1
fi
rm -r "$INSTANCE/skills/review"

# A declared secrets plan holds SecretRefs, never a literal value.
cp "$INSTANCE/humanware.instance.json" "$TEST_ROOT/instance.json"
printf '%s\n' '{"version":1,"protocolVersion":1,"targets":[{"type":"auth-profiles.token.token","path":"profiles.vendor:unattended.token","agentId":"liv","ref":{"source":"exec","provider":"vault","id":"agents/TOKEN"}}]}' > "$INSTANCE/openclaw/token-plan.json"
"$JQ" '.openclaw.secretsPlans = ["openclaw/token-plan.json"]' "$TEST_ROOT/instance.json" > "$INSTANCE/humanware.instance.json"
"$FRAMEWORK/scripts/validate-instance.sh" "$FRAMEWORK" "$INSTANCE" >/dev/null
"$JQ" '.targets[0].value = "literal"' "$INSTANCE/openclaw/token-plan.json" > "$TEST_ROOT/plan.json"
cp "$TEST_ROOT/plan.json" "$INSTANCE/openclaw/token-plan.json"
if "$FRAMEWORK/scripts/validate-instance.sh" "$FRAMEWORK" "$INSTANCE" >/dev/null 2>&1; then
  printf '%s\n' "runtime-boundaries: a literal secret in a secrets plan was not rejected" >&2
  exit 1
fi
cp "$TEST_ROOT/instance.json" "$INSTANCE/humanware.instance.json"
rm "$INSTANCE/openclaw/token-plan.json"

mkdir -p "$INSTANCE/memory"
printf '%s\n' "must not be tracked" > "$INSTANCE/memory/example.md"
git -C "$INSTANCE" add memory/example.md
if "$FRAMEWORK/scripts/validate-instance.sh" "$FRAMEWORK" "$INSTANCE" >/dev/null 2>&1; then
  printf '%s\n' "runtime-boundaries: tracked data was not rejected" >&2
  exit 1
fi

printf '%s\n' "runtime-boundaries: OK"
