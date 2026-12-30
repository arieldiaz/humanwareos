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
AGES="$TEST_ROOT/ages"
mkdir -p "$RUNNING" "$AGENTS" "$AGES" "$OLD/config/services" "$NEW/config/services"
ln -s "$NEW" "$RUNTIME_ROOT/current"
# The build became current an hour ago.
touch -h -t "$(date -v-1H +%Y%m%d%H%M.%S)" "$RUNTIME_ROOT/current"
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
# running NAME [PROGRAM] [ELAPSED]: launchd reports the job loaded with a process, which ps says
# has run for ELAPSED: by default two hours, so it started under an earlier build.
PIDS=100
running() {
  PIDS=$((PIDS + 1))
  printf '\tpath = %s/test.%s.plist\n\tprogram = %s\n\tpid = %s\n' "$AGENTS" "$1" "${2:-/bin/sh}" "$PIDS" > "$RUNNING/test.$1"
  echo "${3:- 02:00:00}" > "$AGES/$PIDS"
}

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
# Started ten minutes ago, after the build became current.
service recent keepalive; running recent /bin/sh "10:00"
# A keepalive job whose program lives under `current` but outside the service trees.
service outside keepalive; running outside
sed -i '' 's|config/services/outside/run.sh|framework/ops/outside.py|' "$AGENTS/test.outside.plist"
printf '{"labelPrefix":"test","services":[%s]}\n' "$DECLARED" > "$NEW/config/services/services.json"
# An installed job the runtime does not declare is never touched.
service undeclared keepalive; running undeclared
echo changed > "$NEW/framework/services/undeclared/server.mjs"

# A restart gives the job a process five seconds old.
cat > "$TEST_ROOT/launchctl" <<FAKE
#!/bin/sh
case "\$1" in
  list) echo 'PID Status Label'; for job in "$RUNNING"/*; do echo "42 0 \${job##*/}"; done ;;
  print) cat "$RUNNING/\${2##*/}" 2>/dev/null || exit 113 ;;
  kickstart) [ "\$2" = -k ] && echo "\${3##*/}" >> "$KICKED" && echo 00:05 > "$AGES/\$(sed -n 's/.*pid = //p' "$RUNNING/\${3##*/}")" ;;
  *) exit 2 ;;
esac
FAKE
printf '#!/bin/sh\ncat "%s/$4"\n' "$AGES" > "$TEST_ROOT/ps"
chmod +x "$TEST_ROOT/launchctl" "$TEST_ROOT/ps"
export LAUNCHCTL="$TEST_ROOT/launchctl" PS="$TEST_ROOT/ps"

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
case "$output" in *"examined 7 candidate jobs"*) ;; *) echo "zero-match line missing or wrong: $output" >&2; exit 1 ;; esac
# A build without a declaration is stated, not silent.
output=$("$RUNTIME_SCRIPT" services "$NEW" "$OLD" 2>&1)
case "$output" in *"no services declaration"*) ;; *) echo "missing declaration was silent: $output" >&2; exit 1 ;; esac

# A service keeps running the build it started from, and nothing outside it says which. While a
# declared job's process predates the current build, prune deletes no build at all.
builds() { ls "$RUNTIME_ROOT/runtime" | sort | tr '\n' ' '; }
pruned() { HOME="$TEST_ROOT/home" "$RUNTIME_SCRIPT" prune "$RUNTIME_ROOT" "$TEST_ROOT/data" 3 2>&1; }
for i in 1 2 3 4 5; do mkdir "$RUNTIME_ROOT/runtime/2026010${i}T000000Z-build"; done
output=$(pruned)
test "$(builds)" = "20260101T000000Z-build 20260102T000000Z-build 20260103T000000Z-build 20260104T000000Z-build 20260105T000000Z-build new old "
case "$output" in *"retained every runtime"*"test.unchanged"*) ;; *) echo "held builds were not explained: $output" >&2; exit 1 ;; esac
case "$output" in *"test.recent"*|*"test.stopped"*) echo "a job on the current build held builds: $output" >&2; exit 1 ;; esac
# Six builds beside the current one are twice what prune keeps: not yet more, so nothing restarts.
: > "$KICKED"
"$RUNTIME_SCRIPT" services "$NEW" "$NEW" > /dev/null
test ! -s "$KICKED"
# A seventh is. Every running keepalive job that predates the current build restarts, unchanged
# as it is and wherever under `current` its program lives; one started since (the two restarted
# above among them), a stopped one and a scheduled one do not.
mkdir "$RUNTIME_ROOT/runtime/20260106T000000Z-build"
"$RUNTIME_SCRIPT" services "$NEW" "$NEW" > /dev/null
test "$(tr '\n' ' ' < "$KICKED")" = "test.outside test.unchanged "
# The scheduled job is still mid-run on its earlier build, so the builds stay.
output=$(pruned)
test -d "$RUNTIME_ROOT/runtime/20260101T000000Z-build"
case "$output" in *"retained every runtime"*) ;; *) exit 1 ;; esac
case "$output" in *"test.scheduled"*) ;; *) echo "the scheduled job was not named: $output" >&2; exit 1 ;; esac
case "$output" in *"test.unchanged"*) echo "a restarted job held builds: $output" >&2; exit 1 ;; esac
# A process whose age cannot be read is not assumed to be new.
printf '\tpath = %s/test.scheduled.plist\n\tprogram = /bin/sh\n' "$AGENTS" > "$RUNNING/test.scheduled"
: > "$AGES/$(sed -n 's/.*pid = //p' "$RUNNING/test.recent")"
pruned > /dev/null
test -d "$RUNTIME_ROOT/runtime/20260101T000000Z-build"
echo 10:00 > "$AGES/$(sed -n 's/.*pid = //p' "$RUNNING/test.recent")"
# Its run over, every running job is on the current build and the rest can go: no running
# service is left on a deleted build.
pruned > /dev/null
test "$(builds)" = "20260105T000000Z-build 20260106T000000Z-build new old "
# With nothing waiting to be pruned, the next deploy restarts nothing.
: > "$KICKED"
"$RUNTIME_SCRIPT" services "$NEW" "$NEW" > /dev/null
test ! -s "$KICKED"

echo "openclaw runtime services: OK"
