#!/bin/sh
# surfaces/ios/check-intent-metadata.py passes the metadata of a build whose
# start and stop can run on a locked iPhone and refuses every way of losing
# that. The fixture has the shape Xcode 27.2 extracts; no build is needed.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
CHECK="$ROOT/surfaces/ios/check-intent-metadata.py"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Writes an app whose metadata is the good one with one edit applied, in both
# places the build puts it. $1 is a Python statement over `m`.
app() {
  python3 - "$WORK/Humanware.app" "$1" <<'PY'
import json, sys
from pathlib import Path
def action(opens, modes, stated):
    return {"authenticationPolicy": 0, "isAuthPolExplicit": stated, "openAppWhenRun": opens, "supportedModes": modes}
m = {
    "actions": {
        "StartCaptureIntent": action(False, 1, True),
        "StopCaptureIntent": action(False, 1, True),
        "OpenCaptureIntent": action(True, 2, False),
    },
    "autoShortcuts": [
        {"actionIdentifier": "StartCaptureIntent", "phraseTemplates": [{"key": "${applicationName} log"}]},
        {"actionIdentifier": "StopCaptureIntent", "phraseTemplates": [{"key": "Stop ${applicationName} log"}]},
    ],
}
exec(sys.argv[2])
for folder in ("", "PlugIns/HumanwareWidgets.appex"):
    path = Path(sys.argv[1], folder, "Metadata.appintents")
    path.mkdir(parents=True, exist_ok=True)
    (path / "extract.actionsdata").write_text(json.dumps(m))
PY
}

# $1 the edit, $2 what the refusal must say.
refuses() {
  app "$1"
  if "$CHECK" "$WORK/Humanware.app" >"$WORK/out" 2>&1; then
    echo "ios-intent-metadata: accepted: $1" >&2; exit 1
  fi
  grep -q "$2" "$WORK/out" || { echo "ios-intent-metadata: wrong refusal for: $1" >&2; cat "$WORK/out" >&2; exit 1; }
}

app "pass"
"$CHECK" "$WORK/Humanware.app" >"$WORK/out"
grep -q "app: StartCaptureIntent: policy always allowed (stated); background; does not open the app" "$WORK/out"
grep -q "widgets: OpenCaptureIntent: policy always allowed (by default); foreground; opens the app" "$WORK/out"

for intent in StartCaptureIntent StopCaptureIntent; do
  refuses "m['actions']['$intent']['isAuthPolExplicit'] = False" "$intent must state the always-allowed"
  refuses "m['actions']['$intent']['authenticationPolicy'] = 1" "$intent must state the always-allowed"
  refuses "m['actions']['$intent']['authenticationPolicy'] = 2" "$intent must state the always-allowed"
  refuses "m['actions']['$intent']['supportedModes'] = 9" "$intent must run in the background only, not background + foreground dynamic"
  refuses "m['actions']['$intent']['supportedModes'] = 2" "$intent must run in the background only, not foreground"
  refuses "m['actions']['$intent']['openAppWhenRun'] = True" "$intent must not open the app"
  refuses "del m['actions']['$intent']['supportedModes']" "$intent must run in the background only"
  refuses "del m['actions']['$intent']" "$intent is missing"
  refuses "m['autoShortcuts'] = [s for s in m['autoShortcuts'] if s['actionIdentifier'] != '$intent']" "$intent has lost the phrase"
done
refuses "m['actions']['OpenCaptureIntent']['openAppWhenRun'] = False" "OpenCaptureIntent must open the app"
refuses "m['autoShortcuts'][0]['phraseTemplates'] = [{'key': 'Start \${applicationName} log'}]" 'StartCaptureIntent has lost the phrase "${applicationName} log"'

rm -rf "$WORK/Humanware.app"
mkdir "$WORK/Humanware.app"
if "$CHECK" "$WORK/Humanware.app" >"$WORK/out" 2>&1; then
  echo "ios-intent-metadata: accepted an app with no metadata" >&2; exit 1
fi
grep -q "no intent metadata" "$WORK/out"

printf '%s\n' "ios-intent-metadata: OK"
