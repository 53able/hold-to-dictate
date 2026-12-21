#!/bin/bash
# Self-test for Scripts/check-architecture.sh. Builds temp trees from
# Scripts/tests/check-architecture-fixture/ and asserts the checker accepts/rejects them.
# Real-tree assertions run only once Sources/DictationCore/Domain exists and the real
# allowlist has at least one entry.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/.." && pwd)"
fixture="$here/tests/check-architecture-fixture"
checker="$here/check-architecture.sh"
real_root="$repo/Sources/DictationCore"
real_allowlist="$here/architecture-allowlist.txt"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

total=0
failures=0
out=""
status=0

run_checker() { # root allowlist
  if out="$("$checker" --root "$1" --allowlist "$2" 2>&1)"; then status=0; else status=$?; fi
}

pass() { total=$((total + 1)); echo "PASS: $1"; }
fail() {
  total=$((total + 1)); failures=$((failures + 1))
  echo "FAIL: $1 -- $2"
  echo "$out" | sed 's/^/      | /'
}

expect_pass() { # name root allowlist
  run_checker "$2" "$3"
  if [ "$status" -eq 0 ]; then pass "$1"; else fail "$1" "expected exit 0, got $status"; fi
}

# Patterns are fixed strings expected in the output; a leading '!' means "must not appear".
expect_fail() { # name root allowlist [pattern...]
  local name=$1 root=$2 allowlist=$3 p
  shift 3
  run_checker "$root" "$allowlist"
  if [ "$status" -eq 0 ]; then fail "$name" "expected non-zero exit, got 0"; return; fi
  for p in "$@"; do
    if [ "${p:0:1}" = "!" ]; then
      if grep -qF -- "${p:1}" <<<"$out"; then fail "$name" "unexpected output: ${p:1}"; return; fi
    elif ! grep -qF -- "$p" <<<"$out"; then
      fail "$name" "missing output: $p"; return
    fi
  done
  pass "$name"
}

tree() { # case-name -> prints path of a fresh copy
  rm -rf "$work/$1"
  cp -R "$fixture/$1" "$work/$1"
  echo "$work/$1"
}

empty_al="$fixture/allowlists/empty.txt"

fixture_cases() {
  local d

  d="$(tree domain-violation)"
  expect_fail "1. Domain referencing LocalCleaner/UserDefaults/NSMenuItem fails" "$d" "$empty_al" \
    "Domain/Bad.swift:3:LocalCleaner" "Domain/Bad.swift:4:UserDefaults" "Domain/Bad.swift:5:NSMenuItem"

  d="$(tree application-violation)"
  expect_fail "2. Application calling WhisperKitTranscriber.isSilent fails" "$d" "$empty_al" \
    "Application/Bad.swift:4:WhisperKitTranscriber"

  d="$(tree clean)"
  expect_pass "3. MetricsSink / NSLock / NSError / NSRange / DictationMetric pass" "$d" "$empty_al"

  d="$(tree strings-ok)"
  expect_pass "4a. '//' and symbols inside string literals and comments are not reported" "$d" "$empty_al"

  d="$(tree strings-tail)"
  expect_fail "4b. code after a string containing '//' is still parsed" "$d" "$empty_al" \
    "Domain/Tail.swift:2:Recorder" "Domain/Tail.swift:3:PasteInserter" \
    "Domain/Tail.swift:4:Metrics" "Domain/Tail.swift:6:HotkeyMonitor" "!WhisperKitTranscriber"

  d="$(tree clean)"; rm -rf "$d/Domain"
  expect_fail "5a. missing Domain/ fails" "$d" "$empty_al" "required directory missing"
  d="$(tree clean)"; rm -rf "$d/Application"
  expect_fail "5b. missing Application/ fails" "$d" "$empty_al" "required directory missing"

  d="$(tree imports)"
  expect_fail "5c. forbidden framework imports fail (incl. @preconcurrency, #if canImport)" "$d" "$empty_al" \
    "Domain/Imports.swift:2:AppKit" "Domain/Imports.swift:3:WhisperKit" \
    "Domain/Imports.swift:5:AVFoundation" "Domain/Imports.swift:7:CoreGraphics" "!Imports.swift:1:"

  d="$(tree allowlisted)"
  expect_fail "6a. violation without allowlist entry fails" "$d" "$empty_al" "Domain/Legacy.swift:2:LocalCleaner"
  expect_fail "6b. stale allowlist entry fails" "$d" "$fixture/allowlists/stale.txt" "stale allowlist entry"
  expect_fail "7. occurrences above allowlisted count fail" "$d" "$fixture/allowlists/too-low.txt" "exceed allowlisted count"
  expect_pass "8. violation with matching allowlist entry passes" "$d" "$fixture/allowlists/ok.txt"
}

real_tree_enabled() {
  [ -d "$real_root/Domain" ] && [ -d "$real_root/Application" ] \
    && grep -Eqv '^[[:space:]]*(#|$)' "$real_allowlist"
}

real_tree_cases() {
  expect_pass "real. committed allowlist passes on the real tree" "$real_root" "$real_allowlist"

  awk '/^[[:space:]]*(#|$)/ { print; next } !dropped { dropped = 1; next } { print }' \
    "$real_allowlist" > "$work/real-minus-one.txt"
  expect_fail "real. dropping one allowlist entry fails (checker catches real violations)" \
    "$real_root" "$work/real-minus-one.txt" "forbidden (not in allowlist)"

  { cat "$real_allowlist"; printf '\nDomain/NoSuchFile.swift:LocalCleaner:1:test\n'; } > "$work/real-plus-stale.txt"
  expect_fail "real. stale allowlist entry fails" "$real_root" "$work/real-plus-stale.txt" "stale allowlist entry"
}

fixture_cases

if real_tree_enabled; then
  real_tree_cases
else
  echo "SKIP: real-tree assertions (need Sources/DictationCore/{Domain,Application} and a non-empty Scripts/architecture-allowlist.txt)"
fi

echo
echo "$((total - failures))/$total passed"
[ "$failures" -eq 0 ]
