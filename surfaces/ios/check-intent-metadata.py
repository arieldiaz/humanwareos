#!/usr/bin/env python3
"""Fails a build whose recording intents could not run on a locked iPhone.

Usage: check-intent-metadata.py <built Humanware.app>

Reads the App Intents metadata the build extracted, which is what Siri, the
Lock Screen and the Action button read: Metadata.appintents/extract.actionsdata
in the app and in its widget extension. The start and the stop must state the
always-allowed authentication policy, run in the background only and never open
the app; the intent that opens the app must still open it; and the phrases the
owner knows must still be there. See README.md, "Recording without opening the
app".

Apple does not document this file. The numbers were read from builds of
throwaway intents with Xcode 27.2 (27B52): authenticationPolicy 0 always
allowed, 1 requires authentication, 2 requires this device unlocked;
supportedModes is a bit set, 1 background, 2 foreground, 4 foreground deferred,
8 foreground dynamic. A field that is missing is a failure, never a pass.
"""
import json
import sys
from pathlib import Path

POLICIES = {0: "always allowed", 1: "requires authentication", 2: "requires this device unlocked"}
MODES = {1: "background", 2: "foreground", 4: "foreground deferred", 8: "foreground dynamic"}
METADATA = "Metadata.appintents/extract.actionsdata"
RECORDING = ("StartCaptureIntent", "StopCaptureIntent")
OPENING = "OpenCaptureIntent"
PHRASES = {"StartCaptureIntent": "${applicationName} log", "StopCaptureIntent": "Stop ${applicationName} log"}


def modes(value):
    if not isinstance(value, int):
        return f"unreadable ({value!r})"
    return " + ".join(name for bit, name in MODES.items() if value & bit) or f"none ({value})"


def describe(action):
    policy = action.get("authenticationPolicy")
    stated = {True: "stated", False: "by default"}.get(action.get("isAuthPolExplicit"), "unreadable")
    opens = {True: "opens the app", False: "does not open the app"}.get(action.get("openAppWhenRun"), "unreadable")
    return f"policy {POLICIES.get(policy, f'unreadable ({policy!r})')} ({stated}); {modes(action.get('supportedModes'))}; {opens}"


def problems(metadata, where):
    """What in one extract.actionsdata would make a locked start or stop ask for an unlock."""
    found = []
    actions = metadata.get("actions", {})
    for name in RECORDING:
        action = actions.get(name)
        if action is None:
            found.append(f"{where}: {name} is missing")
            continue
        if action.get("authenticationPolicy") != 0 or action.get("isAuthPolExplicit") is not True:
            found.append(f"{where}: {name} must state the always-allowed authentication policy")
        if action.get("supportedModes") != 1:
            found.append(f"{where}: {name} must run in the background only, not {modes(action.get('supportedModes'))}")
        if action.get("openAppWhenRun") is not False:
            found.append(f"{where}: {name} must not open the app")
    if actions.get(OPENING, {}).get("openAppWhenRun") is not True:
        found.append(f"{where}: {OPENING} must open the app")
    return found


def missing_phrases(metadata, where):
    spoken = {s.get("actionIdentifier"): [p.get("key") for p in s.get("phraseTemplates", [])]
              for s in metadata.get("autoShortcuts", [])}
    return [f"{where}: {name} has lost the phrase \"{phrase}\""
            for name, phrase in PHRASES.items() if phrase not in spoken.get(name, [])]


def main(app):
    files = [("app", app / METADATA), ("widgets", app / "PlugIns/HumanwareWidgets.appex" / METADATA)]
    found = []
    for where, path in files:
        if not path.is_file():
            found.append(f"{where}: no intent metadata at {path}")
            continue
        metadata = json.loads(path.read_text())
        for name in (*RECORDING, OPENING):
            if name in metadata.get("actions", {}):
                print(f"{where}: {name}: {describe(metadata['actions'][name])}")
        found += problems(metadata, where)
        if where == "app":
            found += missing_phrases(metadata, where)
    for line in found:
        print(f"intent metadata: {line}", file=sys.stderr)
    if found:
        return 1
    print("intent metadata: OK")
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: check-intent-metadata.py <built Humanware.app>")
    sys.exit(main(Path(sys.argv[1])))
