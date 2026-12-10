#!/bin/bash
# Opt-in boot-volume indexing for a dedicated macOS host; no daemon or index deletion.
set -euo pipefail

usage() {
  echo "Usage: $0 status | {on|off} [--apply]" >&2
  exit 2
}
[ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage
mode=$1
apply=0
case "$mode" in status|on|off) ;; *) usage ;; esac
if [ "$#" -eq 2 ]; then
  [ "$2" = --apply ] && [ "$mode" != status ] || usage
  apply=1
fi
[ "$(/usr/bin/uname -s)" = Darwin ] || { echo 'Requires macOS.' >&2; exit 1; }
volumes=(/)
[ ! -d /System/Volumes/Data ] || volumes+=(/System/Volumes/Data)

if [ "$mode" = status ]; then
  exec /usr/bin/mdutil -s "${volumes[@]}"
fi
if [ "$apply" = 0 ]; then
  printf 'Dry run: set Spotlight indexing %s on the boot volumes:\n' "$mode"
  printf '  %s\n' "${volumes[@]}"
  echo 'Re-run with --apply to change settings. Administrator authentication is required.'
  exit 0
fi
# Elevate mdutil alone, never the shell or any persistent agent service.
needs_sudo=0
if [ "$(/usr/bin/id -u)" != 0 ]; then
  /usr/bin/sudo -n -v || {
    echo 'Run sudo -v locally, then repeat this command in the same terminal.' >&2
    exit 1
  }
  needs_sudo=1
fi
for volume in "${volumes[@]}"; do
  if [ "$needs_sudo" = 1 ]; then
    /usr/bin/sudo -n /usr/bin/mdutil -i "$mode" "$volume"
  else
    /usr/bin/mdutil -i "$mode" "$volume"
  fi
  status=$(/usr/bin/mdutil -s "$volume")
  printf '%s\n' "$status"
  expected='Indexing disabled.'
  [ "$mode" != on ] || expected='Indexing enabled.'
  if ! /usr/bin/grep -Fq "$expected" <<< "$status"; then
    echo "Indexing readback mismatch for $volume; earlier volumes may already be changed." >&2
    exit 1
  fi
done
