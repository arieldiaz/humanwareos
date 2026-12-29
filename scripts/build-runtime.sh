#!/bin/sh
set -eu

usage() {
  printf '%s\n' "Usage: $0 FRAMEWORK_DIR INSTANCE_DIR [--activate]"
}

[ "$#" -ge 2 ] && [ "$#" -le 3 ] || {
  usage >&2
  exit 2
}

FRAMEWORK_DIR=$(CDPATH= cd -- "$1" && pwd)
INSTANCE_DIR=$(CDPATH= cd -- "$2" && pwd)
ACTIVATE=0
if [ "${3:-}" = "--activate" ]; then
  ACTIVATE=1
elif [ "$#" -eq 3 ]; then
  usage >&2
  exit 2
fi

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
JQ=${JQ:-}
if [ -z "$JQ" ]; then
  JQ=$(command -v jq 2>/dev/null) || {
    printf '%s\n' "build-runtime: jq is required" >&2
    exit 2
  }
fi
NODE_BIN=${NODE_BIN:-}
if [ -z "$NODE_BIN" ]; then
  NODE_BIN=$(command -v node 2>/dev/null) || {
    printf '%s\n' "build-runtime: node is required" >&2
    exit 2
  }
fi
"$SCRIPT_DIR/validate-instance.sh" "$FRAMEWORK_DIR" "$INSTANCE_DIR"

RUNTIME_ROOT=$($JQ -r '.paths.runtimeRoot' "$INSTANCE_DIR/humanware.instance.json")
DATA_ROOT=$($JQ -r '.paths.dataRoot' "$INSTANCE_DIR/humanware.instance.json")
FRAMEWORK_REVISION=$(git -C "$FRAMEWORK_DIR" rev-parse HEAD)
if INSTANCE_REVISION=$(git -C "$INSTANCE_DIR" rev-parse HEAD 2>/dev/null); then
  :
else
  INSTANCE_REVISION=uncommitted
fi
INSTANCE_CONTENT_HASH=$(
  cd "$INSTANCE_DIR"
  find . -type f ! -name .git ! -path './.git/*' -print | LC_ALL=C sort | while IFS= read -r file; do
    shasum -a 256 "$file"
  done | shasum -a 256 | /usr/bin/awk '{ print $1 }'
)
if [ -n "$(git -C "$INSTANCE_DIR" status --porcelain 2>/dev/null)" ]; then
  INSTANCE_STATE="${INSTANCE_REVISION}-dirty-${INSTANCE_CONTENT_HASH}"
else
  INSTANCE_STATE=$INSTANCE_REVISION
fi
BUILD_ID="$(date -u +%Y%m%dT%H%M%SZ)-$(printf %.12s "$FRAMEWORK_REVISION")-$(printf %.12s "$INSTANCE_REVISION")-$(printf %.12s "$INSTANCE_CONTENT_HASH")"
FINAL_DIR="$RUNTIME_ROOT/runtime/$BUILD_ID"

[ ! -e "$FINAL_DIR" ] || {
  printf 'build-runtime: build already exists: %s\n' "$FINAL_DIR" >&2
  exit 1
}

mkdir -p "$RUNTIME_ROOT/runtime"
BUILD_DIR=$(mktemp -d "$RUNTIME_ROOT/runtime/.build-$BUILD_ID.XXXXXX")
GATEWAY_STAGE=
trap 'rm -rf "$BUILD_DIR" ${GATEWAY_STAGE:+"$GATEWAY_STAGE"}' EXIT HUP INT TERM

mkdir -p "$BUILD_DIR/instructions" "$BUILD_DIR/config/openclaw" "$BUILD_DIR/framework/scripts" "$BUILD_DIR/framework/runtime" "$BUILD_DIR/framework/ops/openclaw/plugins" "$BUILD_DIR/framework/ops/openclaw/patches" "$BUILD_DIR/framework/ops/openclaw/runtime" "$BUILD_DIR/framework/ops/channels" "$BUILD_DIR/surface"
cp "$FRAMEWORK_DIR/AGENTS.md" "$BUILD_DIR/instructions/AGENTS.md"
cp -R "$FRAMEWORK_DIR/docs" "$BUILD_DIR/instructions/docs"
cp -R "$FRAMEWORK_DIR/agents" "$BUILD_DIR/instructions/agents"
cp -R "$FRAMEWORK_DIR/skills" "$BUILD_DIR/instructions/skills"
cp -R "$FRAMEWORK_DIR/commands" "$BUILD_DIR/instructions/commands"
cp "$FRAMEWORK_DIR/scripts/render-openclaw-runtime-profiles.mjs" "$BUILD_DIR/framework/scripts/render-openclaw-runtime-profiles.mjs"
cp "$FRAMEWORK_DIR/scripts/render-openclaw-config.mjs" "$BUILD_DIR/framework/scripts/render-openclaw-config.mjs"
cp "$FRAMEWORK_DIR/scripts/openclaw-agent-entries.mjs" "$BUILD_DIR/framework/scripts/openclaw-agent-entries.mjs"
cp "$FRAMEWORK_DIR/runtime/profile-catalog.json" "$BUILD_DIR/framework/runtime/profile-catalog.json"
cp "$FRAMEWORK_DIR/ops/openclaw/config.base.json" "$BUILD_DIR/framework/ops/openclaw/config.base.json"
cp "$FRAMEWORK_DIR/scripts/render-openclaw-agent-context.mjs" "$BUILD_DIR/framework/scripts/render-openclaw-agent-context.mjs"
cp "$FRAMEWORK_DIR/scripts/materialize-openclaw-workspaces.mjs" "$BUILD_DIR/framework/scripts/materialize-openclaw-workspaces.mjs"
cp "$FRAMEWORK_DIR/scripts/apply-openclaw-patches.sh" "$BUILD_DIR/framework/scripts/apply-openclaw-patches.sh"
cp "$FRAMEWORK_DIR/scripts/runtime-restart-guard.sh" "$BUILD_DIR/framework/scripts/runtime-restart-guard.sh"
cp "$FRAMEWORK_DIR/scripts/document-workspace-server.mjs" "$BUILD_DIR/framework/scripts/document-workspace-server.mjs"
for plugin in run-signature voice-slack; do cp -R "$FRAMEWORK_DIR/ops/openclaw/plugins/$plugin" "$BUILD_DIR/framework/ops/openclaw/plugins/$plugin"; done
cp -R "$FRAMEWORK_DIR/ops/openclaw/patches/." "$BUILD_DIR/framework/ops/openclaw/patches/"
cp -R "$FRAMEWORK_DIR/ops/openclaw/runtime/." "$BUILD_DIR/framework/ops/openclaw/runtime/"
cp -R "$FRAMEWORK_DIR/ops/channels/." "$BUILD_DIR/framework/ops/channels/"
for component in menubar session-console session-records calendar email-intake artifacts health meals dashboard journal photos; do cp -R "$FRAMEWORK_DIR/ops/$component" "$BUILD_DIR/framework/ops/$component"; done
rsync -a --exclude node_modules "$FRAMEWORK_DIR/services/" "$BUILD_DIR/framework/services/"
mkdir -p "$BUILD_DIR/framework/ops/lib"
cp -R "$FRAMEWORK_DIR/ops/lib/." "$BUILD_DIR/framework/ops/lib/"
mkdir -p "$BUILD_DIR/framework/surfaces/macos"
cp -R "$FRAMEWORK_DIR/surfaces/macos/service-app" "$BUILD_DIR/framework/surfaces/macos/service-app"
cp "$INSTANCE_DIR/AGENTS-instance.md" "$BUILD_DIR/instructions/AGENTS-instance.md"
cp -R "$INSTANCE_DIR/agents" "$BUILD_DIR/instructions/agent-overlays"
if [ -d "$INSTANCE_DIR/docs" ]; then
  cp -R "$INSTANCE_DIR/docs/." "$BUILD_DIR/instructions/docs/"
fi
if [ -d "$INSTANCE_DIR/skills" ]; then
  cp -R "$INSTANCE_DIR/skills/." "$BUILD_DIR/instructions/skills/"
fi
cp "$INSTANCE_DIR/humanware.instance.json" "$BUILD_DIR/config/instance.json"
cp -R "$INSTANCE_DIR/runtime" "$BUILD_DIR/config/runtime"
cp -R "$INSTANCE_DIR/channels" "$BUILD_DIR/config/channels"
cp "$INSTANCE_DIR/openclaw/config.patch.json5" "$BUILD_DIR/config/openclaw/config.patch.json5"
cp -R "$INSTANCE_DIR/surfaces" "$BUILD_DIR/config/surfaces"
cp -R "$FRAMEWORK_DIR/surfaces/domain/." "$BUILD_DIR/surface/"
cp "$INSTANCE_DIR/surfaces/domain.json" "$BUILD_DIR/surface/surface.json"
if [ -d "$INSTANCE_DIR/surfaces/static" ]; then
  cp -R "$INSTANCE_DIR/surfaces/static/." "$BUILD_DIR/surface/"
fi
if [ -d "$INSTANCE_DIR/services" ]; then
  mkdir -p "$BUILD_DIR/config/services"
  for source in "$INSTANCE_DIR"/services/*; do
    [ -e "$source" ] || continue
    name=$(basename "$source")
    case "$name" in
      openclaw|openclaw.json) continue ;;
    esac
    cp -R "$source" "$BUILD_DIR/config/services/$name"
  done
  python3 "$FRAMEWORK_DIR/scripts/validate-launchagents.py" "$BUILD_DIR/config/services"
  # Only explicitly declared service runtime dependencies are installed. npm ci
  # replaces any copied development tree; lifecycle scripts are never executed.
  for service_package in "$BUILD_DIR"/config/services/*/package.json "$BUILD_DIR"/framework/services/*/package.json; do
    [ -f "$service_package" ] || continue
    if [ "$("$JQ" -r '.humanwareRuntime // false' "$service_package")" = true ]; then
      (cd "$(dirname "$service_package")" && npm ci --omit=dev --ignore-scripts --no-audit --no-fund) >&2
    fi
  done
fi
"$NODE_BIN" "$FRAMEWORK_DIR/scripts/render-openclaw-agent-context.mjs" "$BUILD_DIR"

# The gateway loads its plugins and secret helper from a directory named by a
# digest of their content (tests left out, symlinks resolved), shared by every
# build that carries the same code. The rendered config, and with it the running
# gateway, therefore changes only when that code does. Each plugin directory is
# self-contained: the gateway cannot restore a plugin that imports outside it.
tree_digest() {
  (cd "$1" && find . -type f -print | LC_ALL=C sort | while IFS= read -r file; do
    if [ -x "$file" ]; then mode=x; else mode=-; fi
    printf '%s %s\n' "$mode" "$(shasum -a 256 "$file")"
  done | shasum -a 256 | cut -c1-16)
}
mkdir -p "$RUNTIME_ROOT/gateway-code"
GATEWAY_STAGE=$(mktemp -d "$RUNTIME_ROOT/gateway-code/.stage.XXXXXX")
mkdir -p "$GATEWAY_STAGE/plugins" "$GATEWAY_STAGE/runtime"
for plugin in run-signature voice-slack; do
  rsync -aL --exclude '*.test.*' --exclude '*.test-*' "$FRAMEWORK_DIR/ops/openclaw/plugins/$plugin" "$GATEWAY_STAGE/plugins/"
done
cp "$FRAMEWORK_DIR/ops/openclaw/runtime/secret-exec.sh" "$GATEWAY_STAGE/runtime/secret-exec.sh"
GATEWAY_DIGEST=$(tree_digest "$GATEWAY_STAGE")
GATEWAY_CODE="$RUNTIME_ROOT/gateway-code/$GATEWAY_DIGEST"
if [ ! -d "$GATEWAY_CODE" ]; then
  # A concurrent build of the same code may land first, and this rename then nests inside it.
  mv "$GATEWAY_STAGE" "$GATEWAY_CODE" 2>/dev/null || :
  rm -rf "$GATEWAY_CODE/$(basename "$GATEWAY_STAGE")"
fi
rm -rf "$GATEWAY_STAGE"
GATEWAY_STAGE=
[ "$(tree_digest "$GATEWAY_CODE")" = "$GATEWAY_DIGEST" ] || {
  printf 'build-runtime: gateway code does not match its name: %s\n' "$GATEWAY_CODE" >&2
  exit 1
}
"$NODE_BIN" "$FRAMEWORK_DIR/scripts/render-openclaw-config.mjs" \
  "$INSTANCE_DIR/openclaw/config.patch.json5" \
  "$INSTANCE_DIR/runtime/profiles.json" \
  "$INSTANCE_DIR/channels/slack.json" \
  "$INSTANCE_DIR/humanware.instance.json" \
  "$BUILD_DIR/config/openclaw/openclaw.json" \
  "$FINAL_DIR" \
  "$GATEWAY_CODE"

"$NODE_BIN" "$FRAMEWORK_DIR/scripts/model-roles.mjs" list "$INSTANCE_DIR/runtime/profiles.json" > "$BUILD_DIR/config/model-roles.json"

# The patch set fingerprint lets activation tell when the installed OpenClaw
# text must return to stock before patches apply again.
PATCH_SET=$(cd "$FRAMEWORK_DIR/ops/openclaw/patches" && find . -type f \( -name 'patch-*.mjs' -o -name 'slack-plugin-root.mjs' -o -path './slack-rich-text/*' \) ! -name '*.test.mjs' | LC_ALL=C sort | while IFS= read -r file; do cat "$file"; done | shasum -a 256 | cut -c1-16)
cat > "$BUILD_DIR/manifest.json" <<EOF
{
  "schemaVersion": 1,
  "buildId": "$BUILD_ID",
  "patchSet": "$PATCH_SET",
  "gatewayCode": "$GATEWAY_DIGEST",
  "createdAt": "$(date -u +%FT%TZ)",
  "frameworkRevision": "$FRAMEWORK_REVISION",
  "instanceRevision": "$INSTANCE_REVISION",
  "instanceState": "$INSTANCE_STATE",
  "instanceContentSha256": "$INSTANCE_CONTENT_HASH",
  "dataRoot": "$DATA_ROOT",
  "mutableStateIncluded": false
}
EOF

(cd "$BUILD_DIR" && find . -type f ! -name SHA256SUMS -print | LC_ALL=C sort | while IFS= read -r file; do shasum -a 256 "$file"; done > SHA256SUMS)
(cd "$BUILD_DIR" && shasum -a 256 -c SHA256SUMS >/dev/null)

mv "$BUILD_DIR" "$FINAL_DIR"
trap - EXIT HUP INT TERM

if [ "$ACTIVATE" -eq 1 ]; then
  NEXT_LINK="$RUNTIME_ROOT/.current-$BUILD_ID"
  ln -s "$FINAL_DIR" "$NEXT_LINK"
  mv -h -f "$NEXT_LINK" "$RUNTIME_ROOT/current"
fi

printf 'build-runtime: built %s\n' "$FINAL_DIR"
[ "$ACTIVATE" -eq 0 ] || printf 'build-runtime: active %s\n' "$RUNTIME_ROOT/current"

# Caddy reads its Caddyfile only on load; reload so routes match the activated surface.
CADDYFILE="$RUNTIME_ROOT/current/config/services/caddy/Caddyfile"
if [ "$ACTIVATE" -eq 1 ] && [ -f "$CADDYFILE" ]; then
  CADDY=${CADDY:-$(command -v caddy 2>/dev/null || printf '%s' /opt/homebrew/bin/caddy)}
  "$CADDY" reload --config "$CADDYFILE" --adapter caddyfile >&2 || {
    printf 'build-runtime: Caddy reload failed; running Caddy still serves the previous config. Fix, then run: "%s" reload --config "%s" --adapter caddyfile\n' "$CADDY" "$CADDYFILE" >&2
    exit 1
  }
  printf 'build-runtime: reloaded Caddy with %s\n' "$CADDYFILE"
fi
