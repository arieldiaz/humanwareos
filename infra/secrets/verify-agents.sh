#!/usr/bin/env bash
# verify-agents: prove the read-only service token in
# ~/.config/humanwareos/doppler.env reads the instance's one project, and that
# each agent's own keys work.
#
# Per agent: one harmless authenticated call per service (Slack auth.test,
# Notion users/me) with that agent's prefixed key (<AGENT>_SLACK_BOT_TOKEN,
# <AGENT>_NOTION_TOKEN), skipped when the key isn't set.
# Prints PASS/FAIL/SKIP per check. Never prints secret values.
#
# Run after any token or project change. It must always pass.
#
# Usage: verify-agents.sh <instance-dir>
# The agents come from humanware.instance.json in that directory.
set -uo pipefail

INSTANCE_DIR="${1:?usage: verify-agents.sh <instance-dir>}"
TOKEN_VAR="DOPPLER_TOKEN_CONFIG"
DOPPLER_ENV_FILE="${HUMANWARE_TOKEN_FILE:-$HOME/.config/humanwareos/doppler.env}"
DOPPLER_BIN="$(command -v doppler || echo /opt/homebrew/bin/doppler)"
MANIFEST="$INSTANCE_DIR/humanware.instance.json"

if [ ! -x "$DOPPLER_BIN" ] || [ ! -f "$DOPPLER_ENV_FILE" ]; then
  echo "verify-agents: needs the doppler CLI and $DOPPLER_ENV_FILE (run setup-doppler.sh first)." >&2
  exit 1
fi
if [ ! -f "$MANIFEST" ] || ! command -v jq >/dev/null 2>&1; then
  echo "verify-agents: needs jq and $MANIFEST." >&2
  exit 1
fi

AGENTS="$(jq -r '.agents[]' "$MANIFEST")"
TOKEN="$(grep "^$TOKEN_VAR=" "$DOPPLER_ENV_FILE" | cut -d= -f2-)"
if [ -z "$TOKEN" ]; then
  echo "FAIL  config identity ($TOKEN_VAR not in $DOPPLER_ENV_FILE)"
  exit 1
fi

FAILURES=0

dp() { DOPPLER_TOKEN="$TOKEN" "$DOPPLER_BIN" "$@" --no-check-version; }

# The value of one key, empty when it is absent or still a TODO placeholder.
secret() {
  local value
  value="$(dp secrets get "$1" --plain 2>/dev/null)" || value=""
  case "$value" in TODO-*) value="" ;; esac
  printf '%s' "$value"
}

check_slack() {
  local agent="$1" key="$2" token ok
  token="$(secret "$key")"
  if [ -z "$token" ]; then
    echo "SKIP  $agent slack    (no $key)"
    return 0
  fi
  ok=$(curl -s https://slack.com/api/auth.test -H "Authorization: Bearer $token" | jq -r '.ok')
  if [ "$ok" = "true" ]; then
    echo "PASS  $agent slack"
  else
    echo "FAIL  $agent slack    (auth.test rejected $key)"
    return 1
  fi
}

check_notion() {
  local agent="$1" key="$2" token obj
  token="$(secret "$key")"
  if [ -z "$token" ]; then
    echo "SKIP  $agent notion   (no $key — shared token or none)"
    return 0
  fi
  obj=$(curl -s https://api.notion.com/v1/users/me \
    -H "Authorization: Bearer $token" -H "Notion-Version: 2022-06-28" | jq -r '.object')
  if [ "$obj" = "user" ]; then
    echo "PASS  $agent notion"
  else
    echo "FAIL  $agent notion   (users/me rejected $key)"
    return 1
  fi
}

key_count="$(dp secrets --only-names --json 2>/dev/null \
  | jq -r 'if type == "array" then .[] else keys[] end' | grep -cv '^DOPPLER_')"
if [ "${key_count:-0}" -gt 0 ]; then
  echo "PASS  config read     (project readable, $key_count keys)"
else
  echo "FAIL  config read     (cannot read the project)"
  FAILURES=$((FAILURES + 1))
fi

for agent in $AGENTS; do
  prefix="$(printf '%s' "$agent" | tr '[:lower:]-' '[:upper:]_')"
  check_slack "$agent" "${prefix}_SLACK_BOT_TOKEN" || FAILURES=$((FAILURES + 1))
  check_notion "$agent" "${prefix}_NOTION_TOKEN" || FAILURES=$((FAILURES + 1))
done

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "verify-agents: ALL PASS"
else
  echo "verify-agents: $FAILURES failure(s)"
  exit 1
fi
