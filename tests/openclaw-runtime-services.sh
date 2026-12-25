#!/bin/bash
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
RUNTIME_SCRIPT="$ROOT/scripts/openclaw-runtime.sh"
TEST_ROOT=$(mktemp -d)
trap '/bin/rm -rf "$TEST_ROOT"' EXIT
RUNTIME_ROOT="$TEST_ROOT/runtime-root"
OLD="$RUNTIME_ROOT/runtime/old"
NEW="$RUNTIME_ROOT/runtime/new"
AGENTS="$TEST_ROOT/LaunchAgents"
RUNNING="$TEST_ROOT/running"
KICKED="$TEST_ROOT/kicked"
mkdir -p "$RUNNING" "$AGENTS" "$OLD/config/services" "$NEW/config/services"
ln -s "$NEW" "$RUNTIME_ROOT/current"
: > "$KICKED"
DECLARED=""

# service NAME KEEPALIVE [ARG_ROOT] [KIND]: a declared job installed as the app runs it, with a config file and a
# code file in both builds. KIND is config (default) or framework: which tree the job's run script lives in.
service() {
  local build keepalive="" arg_root=${3:-$RUNTIME_ROOT/current} kind=${4:-config}
  [ "$2" != keepalive ] || keepalive='<key>KeepAlive</key><true/>'
  for build in "$OLD" "$NEW"; do
    mkdir -p "$build/config/services/$1" "$build/framework/services/$1"
    echo config > "$build/config/services/$1/config.json"
    echo code > "$build/framework/services/$1/server.mjs"
  done
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>Label</key><string>test.%s</string>%s<key>ProgramArguments</key><array><string>/Applications/App.app/Contents/MacOS/App</string><string>run</string><string>%s</string><string>--</string><string>%s/%s/services/%s/run.sh</string></array></dict></plist>\n' \
    "$1" "$keepalive" "$1" "$arg_root" "$kind" "$1" > "$AGENTS/test.$1.plist"
  DECLARED="$DECLARED${DECLARED:+,}{\"name\":\"$1\"}"
}
# running NAME [PROGRAM]: launchd reports the job loaded with a process.
running() { printf '\tpath = %s/test.%s.plist\n\tprogram = %s\n\tpid = 42\n' "$AGENTS" "$1" "${2:-/bin/sh}" > "$RUNNING/test.$1"; }

service code-changed keepalive "" framework; running code-changed
echo changed > "$NEW/framework/services/code-changed/server.mjs"
service config-changed keepalive; running config-changed
echo changed > "$NEW/config/services/config-changed/config.json"
service unchanged keepalive; running unchanged
service scheduled job; running scheduled
echo changed > "$NEW/framework/services/scheduled/server.mjs"
service stopped keepalive
printf '\tpath = %s/test.stopped.plist\n\tprogram = /bin/sh\n' "$AGENTS" > "$RUNNING/test.stopped"
echo changed > "$NEW/framework/services/stopped/server.mjs"
service unloaded keepalive
echo changed > "$NEW/framework/services/unloaded/server.mjs"
service elsewhere keepalive "$TEST_ROOT/other-runtime/current"; running elsewhere
echo changed > "$NEW/framework/services/elsewhere/server.mjs"
service stale-stopped keepalive
printf "\tpath = %s/test.stale-stopped.plist\n\tprogram = %s/deleted-build/run.sh\n" "$AGENTS" "$TEST_ROOT" > "$RUNNING/test.stale-stopped"
service stale-definition keepalive; running stale-definition "$TEST_ROOT/deleted-build/run.sh"
echo changed > "$NEW/framework/services/stale-definition/server.mjs"
printf '{"labelPrefix":"test","services":[%s]}\n' "$DECLARED" > "$NEW/config/services/services.json"
# An installed job the runtime does not declare is never touched.
service undeclared keepalive; running undeclared
echo changed > "$NEW/framework/services/undeclared/server.mjs"

cat > "$TEST_ROOT/launchctl" <<FAKE
#!/bin/sh
case "\$1" in
  print) cat "$RUNNING/\${2##*/}" 2>/dev/null || exit 113 ;;
  kickstart) [ "\$2" = -k ] && echo "\${3##*/}" >> "$KICKED" ;;
  *) exit 2 ;;
esac
FAKE
chmod +x "$TEST_ROOT/launchctl"
export LAUNCHCTL="$TEST_ROOT/launchctl"

status=0
output=$("$RUNTIME_SCRIPT" services "$OLD" "$NEW" 2>&1) || status=$?

test "$(tr '\n' ' ' < "$KICKED")" = "test.code-changed test.config-changed "
test "$status" -eq 1
case "$output" in *"restarted test.code-changed"*"restarted test.config-changed"*) ;; *) echo "restarts were not logged: $output" >&2; exit 1 ;; esac
case "$output" in *"not restarted: test.stale-definition"*) ;; *) echo "stale definition was not reported: $output" >&2; exit 1 ;; esac
case "$output" in *"not restarted: test.stale-stopped"*) ;; *) echo "stopped stale definition was hidden" >&2; exit 1 ;; esac
# Identical builds still expose stale jobs, without restarting anything.
: > "$KICKED"
if "$RUNTIME_SCRIPT" services "$NEW" "$NEW" > /dev/null 2>&1; then exit 1; fi
test ! -s "$KICKED"
rm "$RUNNING/test.stale-stopped" "$RUNNING/test.stale-definition"
# Identical healthy builds restart nothing and succeed, and say how many jobs were examined.
: > "$KICKED"
output=$("$RUNTIME_SCRIPT" services "$NEW" "$NEW" 2>&1)
test ! -s "$KICKED"
case "$output" in *"examined 5 candidate jobs"*) ;; *) echo "zero-match line missing or wrong: $output" >&2; exit 1 ;; esac
# A build without a declaration is stated, not silent.
output=$("$RUNTIME_SCRIPT" services "$NEW" "$OLD" 2>&1)
case "$output" in *"no services declaration"*) ;; *) echo "missing declaration was silent: $output" >&2; exit 1 ;; esac

echo "openclaw runtime services: OK"
