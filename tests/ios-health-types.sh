#!/bin/sh
# surfaces/ios/check-health-types.py passes when the SDK's HealthKit header defines nothing the app's list of
# types lacks, and fails, naming it, when the header gains an identifier or the list names one the header lacks.
# The headers are written from the list itself, so no SDK is needed.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
CHECK="$ROOT/surfaces/ios/check-health-types.py"
LIST="$ROOT/surfaces/shared/HumanwareKit/Sources/HumanwareKit/HealthTypes.swift"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

python3 - "$LIST" "$WORK" <<'PY'
import re, sys
from pathlib import Path
source, work = Path(sys.argv[1]).read_text(), Path(sys.argv[2])

def block(name, end):
    return re.search(rf"static let {name}\b[^=]*=\s*\[(.*?){end}", source, re.S).group(1)

lines = []
for name in ("dailyQuantities", "sparseQuantities"):
    lines += [f"HK_EXTERN HKQuantityTypeIdentifier const HKQuantityTypeIdentifier{n} API_AVAILABLE(ios(8.0)); // x, Cumulative"
              for n in re.findall(r'\.init\("(\w+)", "[^"]*"\)', block(name, r"\n    \]"))]
lines += [f"HK_EXTERN HKQuantityTypeIdentifier const HKQuantityTypeIdentifier{n} API_AVAILABLE(ios(8.0));" for n in re.findall(r'"(\w+)"', block("dedicatedQuantities", r"\]"))]
lines += [f"HK_EXTERN HKCategoryTypeIdentifier const HKCategoryTypeIdentifier{n} API_AVAILABLE(ios(8.0));" for n in re.findall(r'"(\w+)"', block("categories", r"\]"))]
for name in ("carried", "records"):
    lines += [f"HK_EXTERN NSString * const {c} API_AVAILABLE(ios(8.0));" for c in re.findall(r'\.init\("\w+", "(\w+)"\)', block(name, r"\n    \]"))]
lines += [f"HK_EXTERN NSString * const {c} API_AVAILABLE(ios(8.0));" for c in re.findall(r'\("(\w+)", "', block("excluded", r"\n    \]"))]
good = "\n".join(lines) + "\n"
(work / "good.h").write_text(good)
(work / "newer.h").write_text(good + "HK_EXTERN HKQuantityTypeIdentifier const HKQuantityTypeIdentifierBrandNewMeasure API_AVAILABLE(ios(99.0)); // x, Cumulative\n")
(work / "newer-category.h").write_text(good + "HK_EXTERN HKCategoryTypeIdentifier const HKCategoryTypeIdentifierBrandNewSymptom API_AVAILABLE(ios(99.0));\n")
(work / "older.h").write_text(good.replace("HKQuantityTypeIdentifierStepCount ", "HKQuantityTypeIdentifierStepCountX "))
PY

"$CHECK" "$WORK/good.h" >"$WORK/good.out"
grep -q "are read or excluded by name" "$WORK/good.out" || { echo "FAIL: the matching header did not pass"; cat "$WORK/good.out"; exit 1; }

for case in "newer.h:BrandNewMeasure" "newer-category.h:BrandNewSymptom" "older.h:StepCount"; do
  file=${case%%:*}
  name=${case##*:}
  if "$CHECK" "$WORK/$file" >"$WORK/out" 2>"$WORK/err"; then echo "FAIL: $file passed"; exit 1; fi
  grep -q "$name" "$WORK/err" || { echo "FAIL: $file failed without naming $name"; cat "$WORK/err"; exit 1; }
done
echo "ios-health-types: ok"
