#!/bin/bash
# Exercise command boundaries without changing the CI host's indexing.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cat > "$work/bin/mdutil" <<'SH'
#!/bin/bash
echo "$*" >> "$CALLS"
if [ "$1" = -i ]; then
  [ "${FAIL_MUTATION:-0}" != 1 ] || exit 1
  echo "$2" > "$STATE"
else
  state=$(cat "$STATE")
  [ "${MISMATCH:-0}" != 1 ] || state=on
  case "$state" in on) echo 'Indexing enabled.' ;; off) echo 'Indexing disabled.' ;; esac
fi
SH
cat > "$work/bin/id" <<'SH'
#!/bin/bash
echo "${TEST_UID:-0}"
SH
cat > "$work/bin/uname" <<'SH'
#!/bin/bash
echo Darwin
SH
cat > "$work/bin/sudo" <<'SH'
#!/bin/bash
[ "${DENY_SUDO:-0}" != 1 ] || exit 1
[ "$1" = -n ] || exit 1
shift
[ "$1" != -v ] || exit 0
exec "$@"
SH
chmod +x "$work/bin/"*
# Rewrite only the test copy, leaving production tool paths absolute.
sed -e "s|/usr/bin/mdutil|$work/bin/mdutil|g" -e "s|/usr/bin/id|$work/bin/id|g" -e "s|/usr/bin/uname|$work/bin/uname|g" -e "s|/usr/bin/sudo|$work/bin/sudo|g" "$root/ops/macos/spotlight.sh" > "$work/spotlight.sh"
export CALLS="$work/calls" STATE="$work/state"
echo on > "$STATE"
touch "$CALLS"
bash "$work/spotlight.sh" off
[ ! -s "$CALLS" ]
if bash "$work/spotlight.sh" off --unexpected; then exit 1; fi
[ ! -s "$CALLS" ]
bash "$work/spotlight.sh" off --apply
[ "$(cat "$STATE")" = off ]
bash "$work/spotlight.sh" on --apply
[ "$(cat "$STATE")" = on ]
if MISMATCH=1 bash "$work/spotlight.sh" off --apply; then exit 1; fi
if FAIL_MUTATION=1 bash "$work/spotlight.sh" off --apply; then exit 1; fi
> "$CALLS"
if TEST_UID=501 DENY_SUDO=1 bash "$work/spotlight.sh" off --apply; then exit 1; fi
[ ! -s "$CALLS" ]
TEST_UID=501 bash "$work/spotlight.sh" off --apply
[ "$(cat "$STATE")" = off ]
echo 'Spotlight command boundaries passed.'
