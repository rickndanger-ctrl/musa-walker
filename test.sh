#!/bin/bash
# Checks the "Trigger: Muse App Only" rule without audio hardware.
#   ./test.sh                 the rule in src/
#   ./test.sh path/to/Rule.swift   another copy of the rule (used to prove the test can fail)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
RULE="${1:-$ROOT/src/MuseOnlyRule.swift}"
[ -f "$RULE" ] || { echo "no rule file at $RULE"; exit 2; }
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

swiftc -swift-version 5 "$RULE" "$ROOT/tests/main.swift" -o "$OUT/rule-test"
"$OUT/rule-test"
