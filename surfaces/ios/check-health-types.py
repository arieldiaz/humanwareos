#!/usr/bin/env python3
"""Fails a build whose list of Apple Health types has drifted from the SDK it builds against.

Usage: check-health-types.py [<HKTypeIdentifiers.h>]

Without an argument it reads the header of the iPhone SDK `xcrun` selects. The app asks to read every
HealthKit identifier, and `HealthTypes.swift` is that list. Every identifier constant the header defines
must be in the list, read or excluded by name, and every name in the list must be in the header, so a new
SDK that adds a type fails here rather than silently leaving the type unread. Exit 0 passes, 1 fails.
"""
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
TYPES = HERE.parent / "shared/HumanwareKit/Sources/HumanwareKit/HealthTypes.swift"
# Types HealthKit has no identifier constant for; the list names them, the header cannot.
NO_CONSTANT = {"Electrocardiogram", "Audiogram", "ClinicalRecord", "VerifiableClinicalRecord", "ActivitySummary"}


PREFIXES = ("HKQuantityTypeIdentifier", "HKCategoryTypeIdentifier")


def bare(name):
    """A quantity or category identifier without its prefix, which is how the list spells the types it reads."""
    for prefix in PREFIXES:
        if name.startswith(prefix):
            return name[len(prefix):]
    return name


def header_names(text):
    """Every identifier constant the header defines, spelled as `bare` spells it."""
    return {bare(name) for name in re.findall(r"HK_EXTERN\s+[\w ]+?\*?\s*const\s+(\w+)", text)}


def block(source, name, end):
    found = re.search(rf"static let {name}\b[^=]*=\s*\[(.*?){end}", source, re.S)
    if not found:
        raise SystemExit(f"check-health-types: HealthTypes.swift has no {name}")
    return found.group(1)


def listed_names(source):
    """What HealthTypes.swift reads or excludes, spelled as `bare` spells it."""
    names = set()
    for name in ("dailyQuantities", "sparseQuantities"):
        names.update(re.findall(r'\.init\("(\w+)", "[^"]*"\)', block(source, name, r"\n    \]")))
    for name in ("carried", "records"):
        for short, constant in re.findall(r'\.init\("(\w+)", (?:"(\w+)"|nil)\)', block(source, name, r"\n    \]")):
            names.add(bare(constant) if constant else short)
    for name in ("dedicatedQuantities", "categories"):
        names.update(re.findall(r'"(\w+)"', block(source, name, r"\]")))
    names.update(bare(c) for c in re.findall(r'\("(\w+)", "', block(source, "excluded", r"\n    \]")))
    return names - NO_CONSTANT


def check(header_text, source):
    header, listed = header_names(header_text), listed_names(source)
    problems = [f"the SDK defines {name}, which HealthTypes.swift neither reads nor excludes" for name in sorted(header - listed)]
    problems += [f"HealthTypes.swift names {name}, which the SDK does not define" for name in sorted(listed - header)]
    return problems, len(header)


def main(argv):
    if argv:
        path = Path(argv[0])
    else:
        sdk = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True, text=True, check=True).stdout.strip()
        path = Path(sdk) / "System/Library/Frameworks/HealthKit.framework/Headers/HKTypeIdentifiers.h"
    problems, count = check(path.read_text(), TYPES.read_text())
    for problem in problems:
        print(f"check-health-types: {problem}", file=sys.stderr)
    if problems:
        return 1
    print(f"check-health-types: all {count} identifiers in {path.name} are read or excluded by name")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
