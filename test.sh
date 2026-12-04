#!/bin/bash
# Checks the two rules that need no hardware: "Trigger: Muse App Only", and who may read the
# call fields of /status.
#   ./test.sh                              the rules in src/
#   ./test.sh Rule.swift [Access.swift]    other copies (used to prove the test can fail)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
RULE="${1:-$ROOT/src/MuseOnlyRule.swift}"
ACCESS="${2:-$ROOT/src/StatusAccess.swift}"
[ -f "$RULE" ] || { echo "no rule file at $RULE"; exit 2; }
[ -f "$ACCESS" ] || { echo "no access file at $ACCESS"; exit 2; }
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

swiftc -swift-version 5 "$RULE" "$ACCESS" "$ROOT/tests/main.swift" -o "$OUT/rule-test"
"$OUT/rule-test"
