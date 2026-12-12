#!/bin/bash
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/patches"
mkdir -p "$TMP/openclaw"
printf '%s\n' '{"version":"2030.1.1"}' > "$TMP/openclaw/package.json"
cat > "$TMP/node" <<'EOF'
#!/bin/bash
set -euo pipefail
if [ "$1" = "-e" ]; then
  printf '%s' "${TEST_OPENCLAW_VERSION:-2030.1.1}"
  exit 0
fi
basename "$1" >> "$PATCH_LOG"
if [ -n "${PATCH_ENV_LOG:-}" ]; then
  printf '%s\n' "${OPENCLAW_PACKAGE_ROOT:-missing}|${OPENCLAW_CORE_DIST:-missing}" >> "$PATCH_ENV_LOG"
fi
if [ "$(basename "$1")" = "patch-2030.1.1-b.mjs" ] && [ "${FAIL_PATCH_B:-0}" = "1" ]; then
  exit 9
fi
EOF
chmod +x "$TMP/node"
touch "$TMP/patches/patch-2030.1.1-b.mjs" "$TMP/patches/patch-2030.1.1-a.mjs" "$TMP/patches/patch-2030.1.1-a.test.mjs"

PATCH_LOG="$TMP/success.log" OPENCLAW_PACKAGE_ROOT="$TMP/openclaw" HUMANWARE_OPENCLAW_PATCH_DIR="$TMP/patches" NODE_BIN="$TMP/node" "$ROOT/scripts/apply-openclaw-patches.sh"
test "$(sed -n '1p' "$TMP/success.log")" = "patch-2030.1.1-a.mjs"
test "$(sed -n '2p' "$TMP/success.log")" = "patch-2030.1.1-b.mjs"
test "$(wc -l < "$TMP/success.log" | tr -d ' ')" = "2"

if PATCH_LOG="$TMP/failure.log" FAIL_PATCH_B=1 OPENCLAW_PACKAGE_ROOT="$TMP/openclaw" HUMANWARE_OPENCLAW_PATCH_DIR="$TMP/patches" NODE_BIN="$TMP/node" "$ROOT/scripts/apply-openclaw-patches.sh"; then
  echo "Expected patch failure to stop the runner" >&2
  exit 1
fi

PATCH_LOG="$TMP/env-run.log" PATCH_ENV_LOG="$TMP/env.log" OPENCLAW_PACKAGE_ROOT="$TMP/openclaw" HUMANWARE_OPENCLAW_PATCH_DIR="$TMP/patches" NODE_BIN="$TMP/node" "$ROOT/scripts/apply-openclaw-patches.sh"
test "$(sed -n '1p' "$TMP/env.log")" = "$TMP/openclaw|$TMP/openclaw/dist"
if PATCH_LOG="$TMP/unsupported.log" TEST_OPENCLAW_VERSION=2026.9.1 OPENCLAW_PACKAGE_ROOT="$TMP/openclaw" HUMANWARE_OPENCLAW_PATCH_DIR="$TMP/patches" NODE_BIN="$TMP/node" "$ROOT/scripts/apply-openclaw-patches.sh"; then
  echo "Expected unreviewed runtime version to fail" >&2
  exit 1
fi
test ! -e "$TMP/unsupported.log"

# A set written for two versions, or no patches at all, refuses rather than applying a part.
touch "$TMP/patches/patch-2030.1.2-c.mjs"
if PATCH_LOG="$TMP/mixed.log" OPENCLAW_PACKAGE_ROOT="$TMP/openclaw" HUMANWARE_OPENCLAW_PATCH_DIR="$TMP/patches" NODE_BIN="$TMP/node" "$ROOT/scripts/apply-openclaw-patches.sh"; then
  echo "Expected a mixed-version patch set to fail" >&2
  exit 1
fi
test ! -e "$TMP/mixed.log"
mkdir "$TMP/empty"
if PATCH_LOG="$TMP/empty.log" OPENCLAW_PACKAGE_ROOT="$TMP/openclaw" HUMANWARE_OPENCLAW_PATCH_DIR="$TMP/empty" NODE_BIN="$TMP/node" "$ROOT/scripts/apply-openclaw-patches.sh"; then
  echo "Expected an empty patch set to fail" >&2
  exit 1
fi

# The shipped file names and the version the patches check name the same release.
names=$(find "$ROOT/ops/openclaw/patches" -maxdepth 1 -name 'patch-*.mjs' ! -name '*.test.mjs' | sed -E 's#^.*/patch-([0-9.]+[0-9])-[^/]*$#\1#' | sort -u)
test "$names" = "$(sed -nE 's/^export const SUPPORTED_VERSION = "([^"]+)";$/\1/p' "$ROOT/ops/openclaw/patches/slack-plugin-root.mjs")"
echo "apply-openclaw-patches tests passed"
