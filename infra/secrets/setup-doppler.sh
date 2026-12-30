#!/usr/bin/env bash
# setup-doppler: create the one Doppler project and its read-only service
# token for a humanwareos instance (see runbook.md).
#
# Usage: setup-doppler.sh
#
# Run as YOU — needs a personal CLI session (`doppler login`), because
# project/token management is a human-tier operation; the runtime only
# ever holds the read-only token this script issues.
#
# Project: $PREFIX-config. Set HUMANWARE_SECRETS_PREFIX if your Doppler
# workplace is shared with other projects. Doppler creates dev/stg/prd configs
# by default; humanwareos uses dev + prd and leaves stg unused.
#
# The service token (config prd, access read) lands in
# ~/.config/humanwareos/doppler.env (mode 600, outside the repo — this file is
# the bootstrap tier, see runbook.md § contract point 4) as
# DOPPLER_TOKEN_CONFIG.
#
# Idempotent: an existing project is kept; the token is only issued if its
# variable is not already in doppler.env (token values are shown once at
# creation, so re-issuing would orphan the old one). Never prints secret
# values — names only.
set -euo pipefail

PREFIX="${HUMANWARE_SECRETS_PREFIX:-humanware}"
PROJECT="$PREFIX-config"
TOKEN_VAR="DOPPLER_TOKEN_CONFIG"
TOKEN_FILE="${HUMANWARE_TOKEN_FILE:-$HOME/.config/humanwareos/doppler.env}"
TOKEN_NAME="launchd"

fail() { echo "setup-doppler: $*" >&2; exit 1; }

doppler me >/dev/null 2>&1 || fail "doppler CLI has no session — run: doppler login"

if doppler projects get "$PROJECT" >/dev/null 2>&1; then
  echo "setup-doppler: project $PROJECT exists"
else
  doppler projects create "$PROJECT" >/dev/null
  echo "setup-doppler: created project $PROJECT"
fi
for c in dev prd; do
  doppler configs get --project "$PROJECT" --config "$c" >/dev/null 2>&1 \
    || fail "project $PROJECT is missing config $c (non-default environments?)"
done

mkdir -p "$(dirname "$TOKEN_FILE")"
umask 077
touch "$TOKEN_FILE"

if grep -q "^${TOKEN_VAR}=" "$TOKEN_FILE"; then
  echo "setup-doppler: $TOKEN_VAR already in $TOKEN_FILE — keeping it"
else
  value="$(doppler configs tokens create "$TOKEN_NAME" \
    --project "$PROJECT" --config prd --access read --plain)"
  [ -n "$value" ] || fail "token creation returned nothing for $PROJECT"
  printf '%s=%s\n' "$TOKEN_VAR" "$value" >>"$TOKEN_FILE"
  echo "setup-doppler: issued $TOKEN_VAR (project $PROJECT, config prd, read-only)"
fi

echo "setup-doppler: done — next: add secrets in the dashboard, then run verify-agents.sh <instance-dir>"
