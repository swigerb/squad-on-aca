#!/usr/bin/env bash
# Tiny bash test helper used by worker/tests/*.sh — no external dependency.
# Intentionally does NOT set -e: it is sourced by test drivers that need to
# keep running after a failed assertion so a full summary can be printed.
set -uo pipefail

TESTS_RUN=0
TESTS_FAILED=0
TESTS_SKIPPED=0

# is_windows_git_bash, print_windows_skip and skip_suite live in platform.sh so
# suites that do not use these counters can share them.
# shellcheck source=platform.sh
source "$(dirname "${BASH_SOURCE[0]}")/platform.sh"

# skip_case <reason> <message>
# Records one environment-dependent case as skipped under Windows Git Bash and
# prints a line the runner counts: `SKIP (<reason>, Windows Git Bash): <message>`.
# Call it only from a branch guarded by is_windows_git_bash. If it is reached
# anywhere else it FAILS rather than skips, so a misplaced call can never hide a
# case on Linux.
skip_case() {
  local reason="$1" msg="${2:-}"
  if ! is_windows_git_bash; then
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_FAILED=$((TESTS_FAILED + 1))
    echo "FAIL: skip_case (${reason}) was reached on a host that is not Windows Git Bash; refusing to skip: ${msg}"
    return 0
  fi
  TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
  print_windows_skip "$reason" "$msg"
}

assert_eq() {
  local expected="$1" actual="$2" msg="${3:-}"
  TESTS_RUN=$((TESTS_RUN + 1))
  if [[ "$expected" != "$actual" ]]; then
    TESTS_FAILED=$((TESTS_FAILED + 1))
    echo "FAIL: ${msg} (expected: '${expected}', actual: '${actual}')"
    return 0
  fi
  echo "ok - ${msg}"
}

assert_contains() {
  local haystack="$1" needle="$2" msg="${3:-}"
  TESTS_RUN=$((TESTS_RUN + 1))
  if [[ "$haystack" != *"$needle"* ]]; then
    TESTS_FAILED=$((TESTS_FAILED + 1))
    echo "FAIL: ${msg} (expected output to contain: '${needle}')"
    echo "--- actual output ---"
    echo "$haystack"
    echo "---------------------"
    return 0
  fi
  echo "ok - ${msg}"
}

assert_ne() {
  local unexpected="$1" actual="$2" msg="${3:-}"
  TESTS_RUN=$((TESTS_RUN + 1))
  if [[ "$unexpected" == "$actual" ]]; then
    TESTS_FAILED=$((TESTS_FAILED + 1))
    echo "FAIL: ${msg} (expected anything BUT: '${unexpected}')"
    return 0
  fi
  echo "ok - ${msg}"
}

assert_not_contains() {
  local haystack="$1" needle="$2" msg="${3:-}"
  TESTS_RUN=$((TESTS_RUN + 1))
  if [[ "$haystack" == *"$needle"* ]]; then
    TESTS_FAILED=$((TESTS_FAILED + 1))
    echo "FAIL: ${msg} (expected output to omit: '${needle}')"
    echo "--- actual output ---"
    echo "$haystack"
    echo "---------------------"
    return 0
  fi
  echo "ok - ${msg}"
}

test_summary() {
  echo ""
  echo "${TESTS_RUN} assertions run, ${TESTS_FAILED} failed."
  if [[ "$TESTS_SKIPPED" -gt 0 ]]; then
    echo "${TESTS_SKIPPED} cases skipped (environment-dependent, Windows Git Bash only)."
  fi
  if [[ "$TESTS_FAILED" -gt 0 ]]; then
    exit 1
  fi
  exit 0
}
