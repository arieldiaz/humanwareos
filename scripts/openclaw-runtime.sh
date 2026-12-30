#!/bin/bash
set -euo pipefail

usage() {
  echo "Usage: $0 prepare FRAMEWORK_DIR INSTANCE_DIR | activate PREPARED_JSON APPROVAL_FILE | prune RUNTIME_ROOT DATA_ROOT [KEEP] | migrations OPENCLAW_PACKAGE STATE_DIR | services PREVIOUS_RUNTIME RUNTIME | path PREVIOUS_RUNTIME RUNTIME LIVE_CONFIG OPENCLAW_PACKAGE VERSION MIGRATIONS_FILE" >&2
  exit 2
}

[ "$#" -ge 1 ] || usage
ACTION=$1
shift
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
JQ=${JQ:-/usr/bin/jq}
NODE_BIN=${NODE_BIN:-/opt/homebrew/opt/node/bin/node}
OPENCLAW_BIN=${OPENCLAW_BIN:-/opt/homebrew/bin/openclaw}
PACKAGE_TARGET=${OPENCLAW_PACKAGE_ROOT:-/opt/homebrew/lib/node_modules/openclaw}
LAUNCHCTL=${LAUNCHCTL:-/bin/launchctl}
PS=${PS:-/bin/ps}
CURL=${CURL:-/usr/bin/curl}

# Builds and deploy transactions are rebuildable. Keep the newest KEEP of each
# plus whatever `current` points at, so a rollback target always survives.
# A build the live OpenClaw config still references (its secret provider) also
# survives: a prepared but unactivated deploy must not strand the gateway.
# No build is deleted while a declared job's process predates the `current`
# link: it runs an earlier build, and nothing says which.
KEEP=3
prune() {
  [ "$#" -ge 2 ] && [ "$#" -le 3 ] || usage
  local runtime_root=$1 data=$2 keep=${3:-$KEEP} current="" name live_config="$HOME/.openclaw/openclaw.json"
  [ ! -L "$runtime_root/current" ] || current=$(basename "$(readlink "$runtime_root/current")")
  # Snapshot loaded jobs as well as installed plists: editing a plist does not
  # update launchd's loaded definition. Fail closed if either inventory fails.
  local references="" plist launch_root jobs label job remaining
  jobs=$("$LAUNCHCTL" list) || return 1
  while IFS= read -r label; do
    [ -n "$label" ] || continue
    # launchctl list includes per-user XPC jobs that live outside gui/UID.
    job=$("$LAUNCHCTL" print "gui/$(id -u)/$label" 2>/dev/null) ||
      job=$("$LAUNCHCTL" print "user/$(id -u)/$label" 2>/dev/null) || {
        # Short-lived XPC jobs can exit between list and print. Only skip a job
        # after a fresh inventory proves it is gone; a still-listed job fails closed.
        remaining=$("$LAUNCHCTL" list) || return 1
        if printf '%s\n' "$remaining" | awk 'NR > 1 {print $3}' | grep -Fx -- "$label" >/dev/null; then
          echo "cannot inspect loaded service: $label" >&2
          return 1
        fi
        continue
      }
    references="$references
$job"
  done < <(printf '%s\n' "$jobs" | awk 'NR > 1 {print $3}')
  for launch_root in "$HOME/Library/LaunchAgents" /Library/LaunchAgents /Library/LaunchDaemons; do
    [ -d "$launch_root" ] || continue
    for plist in "$launch_root"/*.plist; do
      [ -e "$plist" ] || continue
      references="$references
$(/usr/bin/plutil -convert xml1 -o - "$plist")" || return 1
    done
  done
  local managed since pid stale=""
  if [ -f "$runtime_root/runtime/$current/config/services/services.json" ]; then
    managed=$(managed_jobs "$runtime_root/runtime/$current") || return 1
    since=$(link_age "$runtime_root/current")
    while IFS='|' read -r label _ _ _ pid; do
      [ -z "$pid" ] || ! predates "$pid" "$since" || stale="$stale $label"
    done <<< "$managed"
  fi
  if [ -n "$stale" ]; then
    echo "retained every runtime: these jobs started before the current build was activated:$stale" >&2
  elif [ -d "$runtime_root/runtime" ]; then
    ls -1 "$runtime_root/runtime" | grep -vx -- "$current" | sort -r | tail -n +"$((keep + 1))" | while IFS= read -r name; do
      [ -f "$live_config" ] && grep -qF -- "$runtime_root/runtime/$name/" "$live_config" && continue
      if printf '%s\n' "$references" | grep -F -- "$runtime_root/runtime/$name" >/dev/null; then
        echo "retained runtime $name: referenced by launchd or an installed service" >&2
        continue
      fi
      rm -rf "$runtime_root/runtime/$name"
    done
  fi
  # Gateway code is shared between builds: keep what the live config or a remaining build's config
  # names, and anything younger than a day, which a build still in progress may be about to name.
  # An abandoned staging directory goes the same way.
  local code
  while IFS= read -r code; do
    case "$(basename "$code")" in
      .stage.*) ;;
      *) ! grep -qsF -- "/gateway-code/$(basename "$code")/" "$live_config" "$runtime_root"/runtime/*/config/openclaw/openclaw.json || continue ;;
    esac
    rm -rf "$code"
  done < <(find "$runtime_root/gateway-code" -mindepth 1 -maxdepth 1 -type d -mmin +1440 2>/dev/null)
  if [ -d "$data/operations/deploy-transactions" ]; then
    ls -1 "$data/operations/deploy-transactions" | grep '^openclaw-' | sort -r | tail -n +"$((keep + 1))" | while IFS= read -r name; do
      rm -rf "$data/operations/deploy-transactions/$name"
    done
  fi
  # An approval is valid for at most 30 minutes, so an older pending file can never be consumed.
  if [ -d "$data/operations/control/restart-approvals/pending" ]; then
    find "$data/operations/control/restart-approvals/pending" -name '*.json' -mmin +31 -delete
  fi
  # The verifier owns both jobs. Idle does not mean finished: it sleeps between checks.
}

# The shared state database and every agent database: the files whose schema an OpenClaw build owns.
state_databases() {
  local db
  for db in "$1/state/openclaw.sqlite" "$1"/agents/*/agent/openclaw-agent.sqlite; do
    [ ! -f "$db" ] || echo "$db"
  done
}

# A package declares the schema version it writes; a database behind it is migrated on first
# open, which the displaced package cannot read back, and one ahead of it cannot be opened at
# all. Prints one "kind path found wanted" line per database the package would migrate and
# fails when it could not open one. Reading the header with immutable=1 takes no lock and needs
# no WAL sidecar, so it works beside a running gateway and after a stop; it can only lag a
# header write still in the WAL, which overstates the pending migrations and never hides one.
migrations() {
  [ "$#" -eq 2 ] || usage
  local package=$1 state=$2 db kind wanted found
  while IFS= read -r db; do
    case "$db" in */state/openclaw.sqlite) kind=state ;; *) kind=agent ;; esac
    wanted=$($JQ -er ".openclaw.schemaVersions.$kind" "$package/package.json") || { echo "OpenClaw package $package does not declare its $kind schema version" >&2; return 1; }
    found=$(/usr/bin/sqlite3 "file:$db?immutable=1" 'PRAGMA user_version')
    [ "$found" -le "$wanted" ] || { echo "OpenClaw package $package writes $kind schema $wanted but $db is already at $found; it cannot open this state" >&2; return 1; }
    [ "$found" -eq "$wanted" ] || printf '%s\t%s\t%s\t%s\n' "$kind" "$db" "$found" "$wanted"
  done < <(state_databases "$state")
}

# A SQLite database travels with its -wal and -shm files; a stale journal beside a restored copy would corrupt it.
# A local service loads its code once, so switching `current` does not reach a
# running one. Restart each running keepalive service whose own files differ
# between the two builds; a scheduled job picks the build up on its next run.
# The runtime carries the declared job list (services.json); each job's real
# definition is the installed LaunchAgent launchd reports, whose arguments name
# a path under `<runtime root>/current`.
#
# An unchanged service keeps running the build it started from, which prune
# will not delete from under it. So once more builds wait to be pruned than
# prune keeps, restart every running keepalive job that predates this switch:
# all then run the current build and the next prune can delete the rest.
same_tree() { { [ ! -e "$1" ] && [ ! -e "$2" ]; } || /usr/bin/diff -rq "$1" "$2" >/dev/null 2>&1; }
# The declared jobs of RUNTIME that launchd has loaded from a definition naming
# a path under `current`, one `label|service directory|plist|program|pid` line
# each. The directory is empty for a job outside the two service trees and the
# pid for one without a process.
managed_jobs() {
  local runtime=$1 domain root labels label state plist definition dir arg
  domain="gui/$(id -u)"
  root=$(dirname "$(dirname "$runtime")")/current
  labels=$("$JQ" -r '.labelPrefix as $p | .services[].name | "\($p).\(.)"' "$runtime/config/services/services.json" | sort) || return 1
  while IFS= read -r label; do
    state=$("$LAUNCHCTL" print "$domain/$label" 2>/dev/null) || continue
    plist=$(printf '%s\n' "$state" | sed -n 's/^[[:space:]]*path = //p' | head -1)
    definition=$(/usr/bin/plutil -extract ProgramArguments json -o - "$plist" 2>/dev/null | "$JQ" -r '.[]' 2>/dev/null) || continue
    case "$definition" in *"$root/"*) ;; *) continue ;; esac
    dir=""
    while IFS= read -r arg; do
      case "$arg" in "$root"/config/services/*/*|"$root"/framework/services/*/*) dir=${arg#"$root"/*/services/}; dir=${dir%%/*}; break ;; esac
    done <<< "$definition"
    printf '%s|%s|%s|%s|%s\n' "$label" "$dir" "$plist" \
      "$(printf '%s\n' "$state" | sed -n 's/^[[:space:]]*program = //p' | head -1)" \
      "$(printf '%s\n' "$state" | sed -n 's/^[[:space:]]*pid = //p' | head -1)"
  done <<< "$labels"
}
# Seconds since the `current` link last moved, and whether process PID is at
# least that old. Ages are whole seconds, so two are allowed for rounding, and
# an unreadable age counts as old: a wrongly spared process is the defect.
link_age() { echo "$(($(/bin/date +%s) - $(/usr/bin/stat -f %m "$1")))"; }
predates() {
  local age
  age=$("$PS" -o etime= -p "$1" 2>/dev/null | /usr/bin/awk -F'[-:]' '{ s = $NF + 60 * $(NF - 1); if (NF > 2) s += 3600 * $(NF - 2); if (NF > 3) s += 86400 * $(NF - 3); print s }') || age=""
  [ -z "$age" ] || [ "$age" -ge "$(($2 - 2))" ]
}
services() {
  [ "$#" -eq 2 ] || usage
  local previous=$1 runtime=$2 domain managed since crowded=0 label dir plist program pid examined=0 failed=0
  domain="gui/$(id -u)"
  [ -f "$runtime/config/services/services.json" ] || { echo "no services declaration in $runtime; examined 0 candidate jobs"; return 0; }
  managed=$(managed_jobs "$runtime") || { echo "cannot read the services declaration in $runtime" >&2; return 1; }
  since=$(link_age "$(dirname "$(dirname "$runtime")")/current")
  [ "$(ls -1 "$(dirname "$runtime")" | grep -cvx -- "$(basename "$runtime")")" -le "$((2 * KEEP))" ] || crowded=1
  while IFS='|' read -r label dir plist program pid; do
    [ -n "$label" ] || continue
    examined=$((examined + 1))
    [ "$(/usr/bin/plutil -extract KeepAlive raw -o - "$plist" 2>/dev/null)" = true ] || continue
    # Validate even unchanged or crashed jobs; otherwise a broken definition
    # disappears behind the restart-selection filters.
    if [ ! -x "$program" ]; then
      echo "not restarted: $label runs a program that no longer exists; reinstall its LaunchAgent" >&2
      failed=1
      continue
    fi
    [ -n "$pid" ] || continue
    if [ -z "$dir" ] || { same_tree "$previous/config/services/$dir" "$runtime/config/services/$dir" &&
      same_tree "$previous/framework/services/$dir" "$runtime/framework/services/$dir"; }; then
      [ "$crowded" -eq 1 ] && predates "$pid" "$since" || continue
    fi
    if "$LAUNCHCTL" kickstart -k "$domain/$label"; then
      echo "restarted $label"
    else
      echo "restart failed: $label" >&2
      failed=1
    fi
  done <<< "$managed"
  echo "examined $examined candidate jobs"
  return "$failed"
}

# Which deploy path a candidate build needs. The first output line is the path, the rest say why.
#   switch   nothing the gateway has loaded differs: repoint `current` and leave the gateway alone
#   reload   only settings the gateway applies while running differ: write the config, and the
#            gateway replaces its own plugins once their in-flight runs finish
#   restart  everything else, and everything this cannot prove
# The live settings are the ones proven on an isolated gateway: a new load path for the same
# plugin replaces that plugin, an exec secrets provider's command is read on each use, and the
# media retention window is read by each hourly sweep. Model routing (a provider's model list, the
# model catalog and allowlist, default and per-agent model selection, and worker models and
# thinking) applies without replacing the process. Other keys require approval because hybrid
# reload can restart the gateway for a key it cannot apply hot.
deploy_path() {
  [ "$#" -eq 6 ] || usage
  local previous=$1 runtime=$2 live_config=$3 package=$4 version=$5 migrations=$6 installed keys kind key reasons="" live=""
  because() { reasons="$reasons$1"$'\n'; }
  if [ ! -f "$previous/manifest.json" ]; then
    because "there is no active build to compare with"
  else
    [ "$($JQ -r '.patchSet // ""' "$previous/manifest.json")" = "$($JQ -r '.patchSet // ""' "$runtime/manifest.json")" ] || because "the OpenClaw patch set changed"
    [ "$($JQ -cS '.openclaw.plugins' "$previous/config/instance.json")" = "$($JQ -cS '.openclaw.plugins' "$runtime/config/instance.json")" ] || because "the OpenClaw plugin packages changed"
    # Secrets plans apply only while the gateway is stopped.
    [ "$($JQ -cS '.openclaw.secretsPlans // []' "$previous/config/instance.json")" = "$($JQ -cS '.openclaw.secretsPlans // []' "$runtime/config/instance.json")" ] || because "the declared secrets plans changed"
    # Compared as values: a switch leaves the live file as written, whatever a later renderer's key order.
    [ "$($JQ -cS . "$live_config" 2>/dev/null)" = "$($JQ -cS . "$previous/config/openclaw/openclaw.json")" ] || because "the live gateway config is not the active build's"
  fi
  installed=$($JQ -r '.version // ""' "$package/package.json" 2>/dev/null) || installed=""
  [ "$installed" = "$version" ] || because "OpenClaw ${installed:-none} is installed and $version is pinned"
  [ ! -s "$migrations" ] || because "a state database migration is pending"
  if keys=$($JQ -rn --slurpfile live "$live_config" --slurpfile candidate "$runtime/config/openclaw/openclaw.json" '
    def leaf: (type != "object" and type != "array") or length == 0;
    def leaves: [paths(leaf) as $p | [$p, getpath($p)]];
    def plugin: tostring | split("/") | last;
    # Empty fallback arrays are leaves themselves; populated arrays have numeric index leaves.
    def model_field: . == ["primary"] or . == ["fallbacks"]
      or (length == 2 and .[0] == "fallbacks" and (.[1] | type == "number"));
    ($live[0].plugins.load.paths // []) as $loaded | ($candidate[0].plugins.load.paths // []) as $wanted
    | def applies_live: (.[0:3] == ["plugins", "load", "paths"] and length == 4 and ($loaded[.[3]] | plugin) == ($wanted[.[3]] | plugin))
      or (.[0:2] == ["secrets", "providers"] and length >= 4 and (.[3] == "command" or .[3] == "trustedDirs"))
      or . == ["attachments", "ttlHours"]
      or . == ["tools", "sessions", "allowThreadTargets"]
      or .[0:3] == ["agents", "defaults", "models"]
      or (.[0:3] == ["agents", "defaults", "model"] and (.[3:] | model_field))
      or (.[0:2] == ["agents", "entries"] and .[3] == "subagents" and
          (.[4:] == ["thinking"] or .[4:] == ["model"] or (.[4] == "model" and (.[5:] | model_field))))
      or .[0:4] == ["agents", "defaults", "modelPolicy", "allow"]
      or (.[0:2] == ["agents", "entries"] and length >= 4 and (.[3] == "model" or .[3] == "models"))
      or (.[0:2] == ["models", "providers"] and length >= 4 and .[3] == "models");
    ($live[0] | leaves) as $a | ($candidate[0] | leaves) as $b
    | (($a - $b) + ($b - $a)) | map(.[0]) | unique | .[]
    | [(if applies_live then "live" else "restart" end), (map(tostring) | join("."))] | @tsv' 2>/dev/null); then
    while IFS=$'\t' read -r kind key; do
      case "$kind" in
        live) live="${live}config key $key changes"$'\n' ;;
        restart) because "config key $key changes" ;;
      esac
    done <<< "$keys"
  else
    because "the live and candidate gateway configs could not be compared"
  fi
  if [ -n "$reasons" ]; then printf 'restart\n%s' "$reasons"
  elif [ -n "$live" ]; then printf 'reload\n%s' "$live"
  else printf 'switch\nthe gateway config, OpenClaw version, patch set and plugin packages are unchanged\n'
  fi
}

# The gateway process and how long it has served. A live deploy must end with the one it started with.
gateway_identity() {
  local port=$1 pid uptime
  pid=$("$OPENCLAW_BIN" gateway status --json 2>/dev/null | $JQ -r '.service.runtime.pid // empty') || return 1
  [ -n "$pid" ] || return 1
  uptime=$("$CURL" -s -m 5 "http://127.0.0.1:$port/readyz" 2>/dev/null | $JQ -r '.uptimeMs // empty' 2>/dev/null) || uptime=""
  case "$uptime" in ''|*[!0-9.]*) uptime=null ;; esac
  $JQ -n --argjson pid "$pid" --argjson uptimeMs "$uptime" --arg started "$(LC_ALL=C /bin/ps -o lstart= -p "$pid" | /usr/bin/sed 's/^ *//;s/ *$//')" \
    '{pid: $pid, started: $started, uptimeMs: $uptimeMs}'
}

# The running gateway's config state as "saved revision|applied revision|plugin phase". The two
# revisions are equal once it runs the saved config; the phase is `reloading` while it drains for a
# plugin replacement and `failed` when it could neither replace nor restore one. A gateway that
# does not answer leaves the fields empty.
gateway_phase() { "$CURL" -s -m 5 "http://127.0.0.1:$1/readyz" 2>/dev/null | $JQ -r '.pluginReload.phase // ""' 2>/dev/null || :; }
gateway_state() {
  local port=$1 hashes
  hashes=$("$OPENCLAW_BIN" gateway call config.get --json 2>/dev/null | $JQ -r '"\(.configRevisionHash // "")|\(.appliedConfigHash // "")"' 2>/dev/null) || hashes=""
  printf '%s|%s\n' "${hashes:-|}" "$(gateway_phase "$port")"
}

# Where the gateway's log ends now: the cursor gateway_deferred reads from. Empty when unreadable.
gateway_log_cursor() { "$OPENCLAW_BIN" gateway call logs.tail --params '{"limit":1}' --json 2>/dev/null | $JQ -r '.cursor // empty' 2>/dev/null || :; }
# Whether the gateway logged, since CURSOR, that it deferred the plugin replacement. Busy with
# in-flight work, it keeps the previous plugins at once and applies the change itself when that
# work finishes, without ever reporting a plugin phase: only its log tells that from a refusal,
# which it logs as `config reload failed`.
gateway_deferred() {
  case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac
  "$OPENCLAW_BIN" gateway call logs.tail --params "{\"cursor\":$1,\"limit\":5000,\"maxBytes\":1000000}" --json 2>/dev/null |
    $JQ -e '[.lines[]? | select(contains("config reload deferred"))] | length > 0' >/dev/null 2>&1
}

# Wait for the running gateway to take up a written config: its saved revision must leave (`not`)
# or return to (`is`) REVISION. Prints one of:
#   applied      it runs the written config
#   pending      in-flight work outlasted its wait; it keeps the previous plugins and applies the
#                change by itself the moment that work finishes
#   refused      it neither applied the config nor deferred it: it kept the previous plugins
#   failed       it reports a plugin it could neither replace nor restore
#   unreachable  it never answered
# A gateway that is quiet and unapplied after LIVE_REFUSAL_SECONDS has refused the change unless it
# reported a plugin phase (`reloading`) or logged a deferral since LOG_CURSOR. DRAINING=1 says it
# was already waiting on in-flight work, when it does not wait again and cannot refuse.
gateway_settle() {
  local port=$1 relation=$2 revision=$3 drained=${4:-0} cursor=${5:-} waited=0 step=${LIVE_SETTLE_INTERVAL:-3} current applied phase answered=0 moved
  while :; do
    IFS='|' read -r current applied phase <<< "$(gateway_state "$port")"
    if [ "$phase" = failed ]; then echo failed; return; fi
    [ -z "$phase" ] || drained=1
    [ -z "$current" ] || answered=1
    moved=0
    case "$relation" in
      not) [ -z "$current" ] || [ "$current" = "$revision" ] || moved=1 ;;
      is) [ "$current" != "$revision" ] || moved=1 ;;
    esac
    if [ "$moved" -eq 1 ] && [ "$current" = "$applied" ] && [ -z "$phase" ]; then echo applied; return; fi
    if [ "$waited" -ge "${LIVE_REFUSAL_SECONDS:-30}" ]; then
      [ "$answered" -eq 1 ] || { echo unreachable; return; }
      if [ -z "$phase" ] && [ "$drained" -eq 0 ]; then
        if gateway_deferred "$cursor"; then drained=1; else echo refused; return; fi
      fi
    fi
    [ "$waited" -lt "${LIVE_SETTLE_SECONDS:-90}" ] || { echo pending; return; }
    sleep "$step"
    waited=$((waited + step))
  done
}

copy_database() {
  local source=$1 target=$2 part
  mkdir -p "$target"
  for part in "$source" "$source-wal" "$source-shm"; do
    [ ! -f "$part" ] || /bin/cp -pc "$part" "$target/"
  done
}

prepare() {
  [ "$#" -eq 2 ] || usage
  local framework instance data runtime_root version output runtime build_id transaction staged_bin candidate
  framework=$(CDPATH= cd -- "$1" && pwd)
  instance=$(CDPATH= cd -- "$2" && pwd)
  # The only thing prepare prints on stdout is the prepared.json path; everything else goes to stderr.
  exec 3>&1 1>&2
  "$framework/scripts/validate-instance.sh" "$framework" "$instance"
  data=$($JQ -r '.paths.dataRoot' "$instance/humanware.instance.json")
  runtime_root=$($JQ -r '.paths.runtimeRoot' "$instance/humanware.instance.json")
  version=$($JQ -r '.openclaw.version' "$instance/humanware.instance.json")
  prune "$runtime_root" "$data"
  output=$("$framework/scripts/build-runtime.sh" "$framework" "$instance")
  runtime=$(printf '%s\n' "$output" | /usr/bin/sed -n 's/^build-runtime: built //p' | /usr/bin/tail -n 1)
  [ -d "$runtime" ] || { echo "OpenClaw prepare did not produce a runtime" >&2; exit 1; }
  build_id=$($JQ -r '.buildId' "$runtime/manifest.json")
  transaction="$data/operations/deploy-transactions/openclaw-$build_id"
  mkdir -p "$transaction"
  chmod 700 "$transaction"
  /usr/bin/python3 "$framework/scripts/openclaw-package-transaction.py" stage --transaction "$transaction" --version "$version"
  staged_bin="$transaction/staged/node_modules/openclaw/openclaw.mjs"
  candidate="$runtime/config/openclaw/openclaw.json"
  OPENCLAW_STATE_DIR="$transaction/validation-state" OPENCLAW_CONFIG_PATH="$candidate" "$NODE_BIN" "$staged_bin" config validate
  # Load each plugin the config names with the candidate's own loader before anything live is
  # touched: a plugin that cannot register would be missing after a restart and refused by a reload.
  local plugin
  while IFS= read -r plugin; do
    OPENCLAW_STATE_DIR="$transaction/validation-state" OPENCLAW_CONFIG_PATH="$candidate" "$NODE_BIN" "$staged_bin" plugins inspect "$plugin" --runtime --json 2>/dev/null |
      $JQ -e '.plugin.status == "loaded"' >/dev/null || { echo "OpenClaw prepare: plugin $plugin does not load from the candidate build" >&2; exit 1; }
  done < <($JQ -r '.plugins.load.paths[]? | split("/") | last' "$candidate")
  migrations "$transaction/staged/node_modules/openclaw" "$HOME/.openclaw" > "$transaction/migrations"
  $JQ -n \
    --arg framework "$framework" --arg instance "$instance" --arg runtime "$runtime" \
    --arg transaction "$transaction" --arg version "$version" \
    '{schemaVersion:1,framework:$framework,instance:$instance,runtime:$runtime,transaction:$transaction,version:$version}' \
    > "$transaction/prepared.json"
  chmod 600 "$transaction/prepared.json"
  echo "$transaction/prepared.json" >&3
}

activate() {
  [ "$#" -eq 2 ] || usage
  local prepared approval framework instance runtime transaction version data runtime_root current control instance_id db plan
  local port report previous_runtime live_state live_config config_rollback workspace_rollback state_rollback candidate_package candidate_bin candidate_config active=1 previous_patch_set="" stock_needed=0
  local switch_started=0 state_backed_up=0 package_installed=0 config_replaced=0 workspace_applied=0 runtime_switched=0
  prepared=$(CDPATH= cd -- "$(dirname "$1")" && pwd)/$(basename "$1")
  approval=$(CDPATH= cd -- "$(dirname "$2")" && pwd)/$(basename "$2")
  $JQ -e '.schemaVersion == 1' "$prepared" >/dev/null
  framework=$($JQ -r .framework "$prepared")
  instance=$($JQ -r .instance "$prepared")
  runtime=$($JQ -r .runtime "$prepared")
  transaction=$($JQ -r .transaction "$prepared")
  version=$($JQ -r .version "$prepared")
  [ -d "$framework/.git" ] && [ -d "$instance/.git" ] && [ -d "$runtime" ] && [ -d "$transaction" ]
  [ "$version" = "$($JQ -r '.openclaw.version' "$instance/humanware.instance.json")" ]
  data=$($JQ -r '.paths.dataRoot' "$instance/humanware.instance.json")
  runtime_root=$($JQ -r '.paths.runtimeRoot' "$instance/humanware.instance.json")
  current="$runtime_root/current"
  control="$data/operations/control"
  instance_id=$($JQ -r .id "$instance/humanware.instance.json")
  report="$transaction/activation"
  live_state="$HOME/.openclaw"
  live_config="$live_state/openclaw.json"
  config_rollback="$report/openclaw-before.json"
  workspace_rollback="$report/workspaces"
  state_rollback="$report/state"
  candidate_package="$transaction/staged/node_modules/openclaw"
  candidate_bin="$candidate_package/openclaw.mjs"
  candidate_config="$runtime/config/openclaw/openclaw.json"
  [ -f "$candidate_bin" ] || { echo "Prepared OpenClaw candidate is missing: $candidate_bin" >&2; exit 1; }
  [ -f "$candidate_config" ] || { echo "Prepared OpenClaw config is missing: $candidate_config" >&2; exit 1; }
  # Service management refuses a non-canonical config path, so the candidate
  # binary drives the live gateway through the canonical config it is replacing.
  candidate_gateway() {
    "$NODE_BIN" "$candidate_bin" gateway "$@"
  }
  mkdir -p "$report"
  chmod 700 "$report"
  # A candidate that cannot open the databases refuses here, before anything is drained,
  # consumed, or stopped. One it would migrate makes this window back them up and run Doctor.
  migrations "$candidate_package" "$live_state" > "$report/migrations"

  previous_runtime=""
  [ ! -L "$current" ] || previous_runtime=$(readlink "$current")
  printf '%s\n' "$previous_runtime" > "$report/previous-runtime"
  candidate_gateway status --json > "$report/gateway-pre-suspend-status.json"
  deploy_path "$previous_runtime" "$runtime" "$live_config" "$PACKAGE_TARGET" "$version" "$report/migrations" > "$report/path"
  port=$($JQ -r '.port.port // empty' "$report/gateway-pre-suspend-status.json")
  [ -n "$port" ] || port=$($JQ -r '.gateway.port // 18789' "$live_config")
  # A gateway that is not serving has nothing to keep running, and one reporting a plugin it could
  # not replace needs the restart it is asking for.
  if [ "$(head -1 "$report/path")" != restart ]; then
    if ! $JQ -e '.service.loaded == true and .rpc.ok == true' "$report/gateway-pre-suspend-status.json" >/dev/null; then
      printf 'restart\nthe gateway is not running\n' > "$report/path"
    elif [ "$(gateway_phase "$port")" = failed ]; then
      printf 'restart\nthe gateway reports a plugin it could not replace\n' > "$report/path"
    fi
  fi
  if [ "$(head -1 "$report/path")" != restart ]; then
    activate_live
    return
  fi
  # A restart happens only under an approval that allows one. Otherwise the deploy stops here with
  # nothing changed and the approval unconsumed, to be launched again in a quiet hour.
  if ! $JQ -e '.allowRestart == true' "$approval" >/dev/null; then
    echo "Deploy refused: this change needs a gateway restart ($(/usr/bin/sed -n '2,$p' "$report/path" | /usr/bin/paste -sd ';' - | /usr/bin/sed 's/;/; /g')) and its approval does not allow one. Nothing was changed. Launch it with --allow-restart in a quiet hour." >&2
    exit 76
  fi

  # Drain, then consume the approval, then stop: the suspension window is short,
  # so nothing slow may sit between the drain and the stop.
  if $JQ -e '.service.loaded == false and .port.status == "free"' "$report/gateway-pre-suspend-status.json" >/dev/null; then
    active=0
  elif candidate_gateway suspend --wait 60 --expect-final --json > "$report/suspend.json" 2> "$report/suspend.err"; then
    active=0
  fi
  trap 'candidate_gateway resume --json >/dev/null 2>&1 || true' EXIT
  "$framework/scripts/runtime-restart-guard.sh" consume "$control" "$approval" "$instance_id" "$active" "$report/restart-approval.json" > "$report/consumed-approval-path"

  # A changed patch set means the live package carries edits that no longer
  # exist in source; it must return to stock text before patches apply.
  [ ! -f "$previous_runtime/manifest.json" ] || previous_patch_set=$($JQ -r '.patchSet // ""' "$previous_runtime/manifest.json")
  [ "$previous_patch_set" = "$($JQ -r '.patchSet // ""' "$runtime/manifest.json")" ] || stock_needed=1
  cp -p "$live_config" "$config_rollback"
  chmod 600 "$config_rollback"

  rollback() {
    local status=$?
    trap - EXIT HUP INT TERM
    if [ "$status" -ne 0 ]; then
      set +e
      if [ "$switch_started" -eq 1 ]; then
        "$OPENCLAW_BIN" gateway stop --disable --force --json >/dev/null 2>&1
      fi
      if [ "$state_backed_up" -eq 1 ]; then
        local copy db
        while IFS= read -r copy; do
          db="$live_state/${copy#"$state_rollback"/}"
          rm -f "$db" "$db-wal" "$db-shm"
          copy_database "$copy" "$(dirname "$db")"
        done < <(find "$state_rollback" -name '*.sqlite')
      fi
      if [ "$workspace_applied" -eq 1 ]; then
        HUMANWARE_WORKSPACE_BACKUP_DIR="$workspace_rollback" "$NODE_BIN" "$framework/scripts/materialize-openclaw-workspaces.mjs" restore "$workspace_rollback"
      fi
      if [ "$config_replaced" -eq 1 ]; then
        cp -p "$config_rollback" "$live_config"
      fi
      if [ "$package_installed" -eq 1 ]; then
        /usr/bin/python3 "$framework/scripts/openclaw-package-transaction.py" restore --transaction "$transaction" --target "$PACKAGE_TARGET"
      fi
      if [ "$runtime_switched" -eq 1 ] && [ -n "$previous_runtime" ]; then
        local rollback_link="$runtime_root/.rollback-$$"
        ln -s "$previous_runtime" "$rollback_link"
        mv -h -f "$rollback_link" "$current"
      fi
      if [ "$package_installed" -eq 1 ] || [ "$config_replaced" -eq 1 ] || [ "$runtime_switched" -eq 1 ]; then
        "$OPENCLAW_BIN" plugins registry --refresh --json >/dev/null 2>&1
        "$OPENCLAW_BIN" gateway install --force --json >/dev/null 2>&1
      fi
      "$OPENCLAW_BIN" gateway resume --json >/dev/null 2>&1
      "$OPENCLAW_BIN" gateway start --json > "$report/rollback-gateway-start.json" 2>&1
      # A rollback that leaves the gateway down is a second failure; say so instead of implying recovery.
      local attempt=1
      until "$OPENCLAW_BIN" gateway status --require-rpc --json > "$report/rollback-gateway-status.json" 2>&1; do
        if [ "$attempt" -ge 12 ]; then
          echo "OpenClaw rollback left the gateway down: $report/rollback-gateway-status.json" >&2
          break
        fi
        attempt=$((attempt + 1))
        sleep 5
      done
      echo "OpenClaw activation failed; rollback was attempted. Inspect the report before retrying: $report" >&2
    fi
    exit "$status"
  }
  trap rollback EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM

  switch_started=1
  if [ "$active" -eq 0 ] && $JQ -e '.service.loaded == false and .port.status == "free"' "$report/gateway-pre-suspend-status.json" >/dev/null; then
    $JQ -n '{action:"stop",ok:true,result:"already-stopped",message:"Gateway service is not loaded and its port is free."}' > "$report/gateway-stop.json"
  else
    candidate_gateway stop --disable --force --json > "$report/gateway-stop.json"
  fi
  # The first mutation below (a plugin update) already migrates the state database, so the
  # copies are taken before any of it; every database is copied so rollback restores one
  # consistent set, including the agent registry the state database keeps. A declared
  # secrets plan writes agent auth stores, so it takes the same copies.
  if [ -s "$report/migrations" ] || $JQ -e '(.openclaw.secretsPlans // []) | length > 0' "$instance/humanware.instance.json" >/dev/null; then
    while IFS= read -r db; do
      copy_database "$db" "$state_rollback/$(dirname "${db#"$live_state"/}")"
    done < <(state_databases "$live_state")
    state_backed_up=1
  fi
  /usr/bin/python3 "$framework/scripts/openclaw-package-transaction.py" install --transaction "$transaction" --target "$PACKAGE_TARGET" $([ "$stock_needed" -eq 1 ] && echo --force)
  if $JQ -e '.replaced == true' "$transaction/installed.json" >/dev/null; then
    package_installed=1
  fi
  cp -p "$runtime/config/openclaw/openclaw.json" "$live_config"
  chmod 600 "$live_config"
  config_replaced=1
  # A version change refreshes every plugin; a patch-set change refreshes only the Slack plugin the patches edit.
  if $JQ -e '.changed == true' "$transaction/installed.json" >/dev/null; then
    while IFS= read -r plugin; do "$OPENCLAW_BIN" plugins update "$plugin" > "$report/plugin-$(basename "$plugin").log" 2>&1; done < <($JQ -r '.openclaw.plugins[]' "$instance/humanware.instance.json")
  elif [ "$stock_needed" -eq 1 ]; then
    while IFS= read -r plugin; do "$OPENCLAW_BIN" plugins update "$plugin" > "$report/plugin-$(basename "$plugin").log" 2>&1; done < <($JQ -r '.openclaw.plugins[] | select(startswith("@openclaw/slack"))' "$instance/humanware.instance.json")
  fi
  NODE_BIN="$NODE_BIN" "$framework/scripts/apply-openclaw-patches.sh" > "$report/patches.log"
  HUMANWARE_WORKSPACE_BACKUP_DIR="$workspace_rollback" "$NODE_BIN" "$framework/scripts/materialize-openclaw-workspaces.mjs" apply "$runtime" "$live_config"
  workspace_applied=1
  local next_link="$runtime_root/.current-$$"
  ln -s "$runtime" "$next_link"
  mv -h -f "$next_link" "$current"
  runtime_switched=1
  "$OPENCLAW_BIN" plugins registry --refresh --json > "$report/plugin-registry.json"
  "$OPENCLAW_BIN" config validate
  # Doctor owns the agent-database identity migration the new gateway refuses to start without;
  # it exits 1 on an incomplete repair, which rolls the package and the database copies back.
  if [ -s "$report/migrations" ]; then
    "$OPENCLAW_BIN" doctor --fix --non-interactive > "$report/doctor.log" 2>&1
  fi
  # Auth stores accept writes only while the gateway is stopped; an unchanged plan writes nothing.
  while IFS= read -r plan; do
    "$OPENCLAW_BIN" secrets apply --from "$instance/$plan" --allow-exec --json >> "$report/secrets-apply.jsonl"
  done < <($JQ -r '.openclaw.secretsPlans[]?' "$instance/humanware.instance.json")
  "$OPENCLAW_BIN" gateway install --force --json > "$report/gateway-install.json"
  "$OPENCLAW_BIN" gateway start --json > "$report/gateway-start.json"
  local attempt=1
  until "$OPENCLAW_BIN" gateway status --require-rpc --json > "$report/gateway-status.json" 2> "$report/gateway-status.err"; do
    [ "$attempt" -lt 12 ] || { echo "OpenClaw gateway did not become healthy" >&2; exit 1; }
    attempt=$((attempt + 1))
    sleep 5
  done
  trap - EXIT HUP INT TERM
  # The gateway is live; a local service that fails to restart is reported, never rolled back.
  [ -z "$previous_runtime" ] || services "$previous_runtime" "$runtime" > "$report/services.log" 2>&1 ||
    echo "A local service did not restart: $report/services.log" >&2
  echo "Deploy complete: path=restart gateway=restarted ($(/usr/bin/sed -n '2,$p' "$report/path" | /usr/bin/paste -sd ';' - | /usr/bin/sed 's/;/; /g')). OpenClaw $version active. Report: $report"
}

# The deploy that leaves the gateway running, entered from `activate` with its variables: project
# the workspaces, repoint `current`, and for a reload write the config the gateway then applies
# by itself. Rollback restores those three and lets the gateway follow the restored config; only
# a gateway that then reports a plugin it could not restore, or does not answer, is restarted on
# the previous build.
activate_live() {
  local deploy revision="" applied="" phase="" draining=0 log_cursor outcome=untouched gateway attempt
  deploy=$(head -1 "$report/path")
  gateway_identity "$port" > "$report/gateway-before.json" || { echo "Deploy refused: the gateway process could not be identified. Nothing was changed." >&2; exit 1; }
  if [ "$deploy" = reload ]; then
    IFS='|' read -r revision applied phase <<< "$(gateway_state "$port")"
    [ -n "$revision" ] || { echo "Deploy refused: the gateway did not report its config state. Nothing was changed." >&2; exit 1; }
    # A gateway still holding an earlier unapplied config is waiting on in-flight runs. It takes
    # this config up together with that one when they finish, and does not drain again.
    [ "$revision" = "$applied" ] || draining=1
  fi
  # Nothing is interrupted, so active sessions never block a live deploy; the freeze and the
  # single-use approval still apply.
  "$framework/scripts/runtime-restart-guard.sh" consume "$control" "$approval" "$instance_id" 0 "$report/restart-approval.json" > "$report/consumed-approval-path"
  cp -p "$live_config" "$config_rollback"
  chmod 600 "$config_rollback"
  # The gateway watches this file; replace it in one rename so it never reads a partial config.
  write_config() { cp -p "$1" "$live_config.next-$$" && chmod 600 "$live_config.next-$$" && mv -f "$live_config.next-$$" "$live_config"; }
  live_rollback() {
    local status=$?
    trap - EXIT HUP INT TERM
    if [ "$status" -ne 0 ]; then
      set +e
      if [ "$workspace_applied" -eq 1 ]; then
        HUMANWARE_WORKSPACE_BACKUP_DIR="$workspace_rollback" "$NODE_BIN" "$framework/scripts/materialize-openclaw-workspaces.mjs" restore "$workspace_rollback"
      fi
      if [ "$runtime_switched" -eq 1 ]; then
        ln -s "$previous_runtime" "$runtime_root/.rollback-$$"
        mv -h -f "$runtime_root/.rollback-$$" "$current"
      fi
      if [ "$config_replaced" -eq 1 ]; then
        write_config "$config_rollback"
        case "$(gateway_settle "$port" is "$revision" 1)" in
          failed|unreachable)
            echo "The gateway did not recover on the restored config; restarting it on the previous build." >&2
            "$OPENCLAW_BIN" gateway restart --json > "$report/rollback-gateway-restart.json" 2>&1
            attempt=1
            until "$OPENCLAW_BIN" gateway status --require-rpc --json > "$report/rollback-gateway-status.json" 2>&1; do
              if [ "$attempt" -ge 12 ]; then
                echo "Live rollback left the gateway down: $report/rollback-gateway-status.json" >&2
                break
              fi
              attempt=$((attempt + 1))
              sleep "${LIVE_SETTLE_INTERVAL:-5}"
            done ;;
        esac
      fi
      echo "Live deploy failed; the previous build, config and workspaces were restored. Inspect the report before retrying: $report" >&2
    fi
    exit "$status"
  }
  trap live_rollback EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM

  HUMANWARE_WORKSPACE_BACKUP_DIR="$workspace_rollback" "$NODE_BIN" "$framework/scripts/materialize-openclaw-workspaces.mjs" apply "$runtime" "$candidate_config"
  workspace_applied=1
  ln -s "$runtime" "$runtime_root/.current-$$"
  mv -h -f "$runtime_root/.current-$$" "$current"
  runtime_switched=1
  if [ "$deploy" = reload ]; then
    log_cursor=$(gateway_log_cursor)
    write_config "$candidate_config"
    config_replaced=1
    outcome=$(gateway_settle "$port" not "$revision" "$draining" "$log_cursor")
    case "$outcome" in
      failed) echo "The gateway could not replace a plugin from the new build: $("$CURL" -s -m 5 "http://127.0.0.1:$port/readyz" | $JQ -c .pluginReload)" >&2; exit 1 ;;
      refused) echo "The gateway did not take up the new build's plugins and kept the previous ones; its log says why." >&2; exit 1 ;;
      unreachable) echo "The gateway stopped answering after the new config was written." >&2; exit 1 ;;
    esac
  fi
  "$OPENCLAW_BIN" gateway status --require-rpc --json > "$report/gateway-status.json" 2> "$report/gateway-status.err"
  trap - EXIT HUP INT TERM
  gateway_identity "$port" > "$report/gateway-after.json" || {
    echo '{"pid": null, "started": "", "uptimeMs": null}' > "$report/gateway-after.json"
    echo "The gateway process could not be read after the deploy, so that it kept running is unverified." >&2
  }
  # A gateway that restarted itself applied a setting this script wrongly judged live. It is up on
  # the new build, so nothing is rolled back; the report must not claim a live deploy. A restart
  # inside the same process keeps its pid and start time, and shows as a shorter uptime.
  gateway=$($JQ -rn --slurpfile before "$report/gateway-before.json" --slurpfile after "$report/gateway-after.json" '
    $before[0] as $b | $after[0] as $a
    | if $a.pid == null then "unverified"
      elif $a.pid == $b.pid and $a.started == $b.started and ($a.uptimeMs == null or $b.uptimeMs == null or $a.uptimeMs >= $b.uptimeMs) then "same"
      else "restarted-unexpectedly" end')
  [ "$gateway" != restarted-unexpectedly ] || outcome=loaded-at-restart
  $JQ -n --arg path "$deploy" --arg plugins "$outcome" --arg gateway "$gateway" --slurpfile before "$report/gateway-before.json" --slurpfile after "$report/gateway-after.json" \
    --rawfile why "$report/path" '{path: $path, why: ($why | split("\n") | .[1:] | map(select(length > 0))), plugins: $plugins, gateway: $gateway, gatewayBefore: $before[0], gatewayAfter: $after[0]}' > "$report/result.json"
  [ -z "$previous_runtime" ] || services "$previous_runtime" "$runtime" > "$report/services.log" 2>&1 ||
    echo "A local service did not restart: $report/services.log" >&2
  [ "$outcome" != pending ] || echo "Plugin replacement is pending: in-flight runs outlasted the gateway's drain, and it applies the new plugins by itself when they finish."
  echo "Deploy complete: path=$deploy gateway=$gateway pid=$($JQ -r .pid "$report/gateway-after.json") started=\"$($JQ -r .started "$report/gateway-after.json")\" plugins=$outcome ($(/usr/bin/sed -n '2,$p' "$report/path" | /usr/bin/paste -sd ';' - | /usr/bin/sed 's/;/; /g')). Report: $report"
}

case "$ACTION" in
  prepare) prepare "$@" ;;
  activate) activate "$@" ;;
  prune) prune "$@" ;;
  migrations) migrations "$@" ;;
  path) deploy_path "$@" ;;
  services) services "$@" ;;
  *) usage ;;
esac
