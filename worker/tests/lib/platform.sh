#!/usr/bin/env bash
# Host detection and the Windows Git Bash skip primitives for worker/tests/*.sh.
#
# The suites are authoritative on Linux, WSL and CI. A handful of cases depend
# on things Windows Git Bash cannot provide (real symlinks, POSIX file modes,
# MSYS path translation) and are skipped there, loudly and individually, with
# `SKIP (<reason>, Windows Git Bash): <case>`. Everything here is guarded by
# is_windows_git_bash, which reads `uname -s` and nothing else.
#
# Sourced by lib/assert.sh; suites that do not use the assertion counters
# source it directly. Intentionally does NOT set -e or change shell options.

# True only under Windows Git Bash / MSYS2 / Cygwin. There is deliberately no
# environment override: nothing a Linux runner or CI job sets can turn a skip
# on. A host where uname is missing or unrecognised is treated as NOT Windows,
# so the original assertions run.
is_windows_git_bash() {
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) return 0 ;;
    *) return 1 ;;
  esac
}

# print_windows_skip <reason> <message>
# The one place the skip line is formatted; run-tests.sh counts these lines.
print_windows_skip() {
  echo "SKIP (${1}, Windows Git Bash): ${2:-}"
}

# skip_suite <reason> <message>
# Whole-file skip for a suite that is inherently POSIX-only. Exits 77, the code
# run-tests.sh already reports as a skipped suite (never as a pass). If it is
# reached on any host that is not Windows Git Bash it FAILS instead of
# skipping, so a misplaced call can never hide a suite on Linux.
skip_suite() {
  local reason="$1" msg="${2:-}"
  if ! is_windows_git_bash; then
    echo "FAIL: skip_suite (${reason}) was reached on a host that is not Windows Git Bash; refusing to skip: ${msg}"
    exit 1
  fi
  print_windows_skip "$reason" "$(basename "$0") — ${msg}"
  exit 77
}
