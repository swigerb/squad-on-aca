#!/usr/bin/env bash
# Contract tests for worker/tests/run-tests.sh — the harness self-test.
#
# PR #9 shipped a runner that could not report failure. It captured the suite
# status INSIDE the negated condition:
#
#   if ! bash "$test_script"; then
#     status=$?     # $? here is the NEGATED status, i.e. always 0
#     break
#   fi
#
# A failing suite therefore left status=0, and the runner printed
# "All worker capability tests passed." and exited 0. Nothing in the suite could
# detect that, because nothing tested the runner itself.
#
# These tests run the REAL runner against a throwaway directory of synthetic
# suites (via the SQUAD_ACA_TEST_DIR override) and assert its exit code, banner,
# and counts for every outcome: pass, fail, mixed, skip, all-skipped, and empty.
# They also prove the default (no override) discovery path still works, and that
# lib/deps.sh emits a visible SKIP rather than a silent pass.
#
# Finally they check the other half of "a failing suite must fail": a suite
# that sources lib/assert.sh only fails if it ends in test_summary (or the
# squad-hub equivalent). The runner cannot detect a missing footer from the
# exit code alone, so every such suite is checked structurally, with scratch
# mutants proving the check refuses a footerless suite that exits 0.
#
# Everything is created under a self-cleaning temp root; no synthetic suite is
# ever left in worker/tests/, so a normal run is unaffected.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER="${TEST_DIR}/run-tests.sh"
DEPS_LIB="${TEST_DIR}/lib/deps.sh"
TEST_TMP_ROOT="${TEST_DIR}/.tmp-run-tests"

PASS_BANNER="All worker capability tests passed."
FAIL_BANNER="One or more worker capability test suites FAILED."

# shellcheck source=lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"
# shellcheck source=lib/deps.sh
source "${DEPS_LIB}"
require_deps env find

# Single source of truth for the skip code, shared with run-tests.sh.
SKIP_EXIT_CODE="$TEST_SKIP_EXIT_CODE"

echo "== run-tests.sh (harness self-test) =="
rm -rf "$TEST_TMP_ROOT"
mkdir -p "$TEST_TMP_ROOT"
trap 'rm -rf "$TEST_TMP_ROOT"' EXIT

# --- Fixture helpers --------------------------------------------------------

# make_fixture_dir -> prints a fresh, empty directory of synthetic suites.
make_fixture_dir() {
  local dir="${TEST_TMP_ROOT}/case-$$-${RANDOM}"
  mkdir -p "$dir"
  printf '%s\n' "$dir"
}

# make_suite <dir> <name> <exit-code> [message]
# Writes a synthetic suite that echoes a marker and exits with the given code.
make_suite() {
  local dir="$1" name="$2" code="$3" msg="${4:-}"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'echo "ran %s"\n' "$name"
    if [[ -n "$msg" ]]; then printf 'echo "%s"\n' "$msg"; fi
    printf 'exit %s\n' "$code"
  } > "${dir}/${name}"
  chmod +x "${dir}/${name}"
}

# run_runner <fixture-dir> -> sets RUNNER_OUT and RUNNER_RC.
run_runner() {
  RUNNER_OUT="$(SQUAD_ACA_TEST_DIR="$1" bash "$RUNNER" 2>&1)"
  RUNNER_RC=$?
}

# 1. A single failing suite must make the runner fail. This is the exact PR #9
#    regression: the runner previously exited 0 here.
dir="$(make_fixture_dir)"
make_suite "$dir" "test_boom.sh" 1
run_runner "$dir"
assert_eq "1" "$RUNNER_RC" "failing suite: runner exits non-zero"
assert_contains "$RUNNER_OUT" "$FAIL_BANNER" "failing suite: prints the failure banner"
assert_not_contains "$RUNNER_OUT" "$PASS_BANNER" "failing suite: never prints the success banner"
assert_contains "$RUNNER_OUT" "Suites: 0 passed, 1 failed, 0 skipped." "failing suite: counts the failure"
rm -rf "$dir"

# 2. A suite that fails with a code other than 1 (and other than the skip code)
#    is still a failure, not a skip.
dir="$(make_fixture_dir)"
make_suite "$dir" "test_exit78.sh" 78
run_runner "$dir"
assert_eq "1" "$RUNNER_RC" "non-1 failure code: runner exits non-zero"
assert_contains "$RUNNER_OUT" "Suites: 0 passed, 1 failed, 0 skipped." "non-1 failure code: counted as a failure, not a skip"
rm -rf "$dir"

# 3. All-passing suites: green banner, accurate counts, exit 0.
dir="$(make_fixture_dir)"
make_suite "$dir" "test_ok_a.sh" 0
make_suite "$dir" "test_ok_b.sh" 0
run_runner "$dir"
assert_eq "0" "$RUNNER_RC" "all passing: runner exits 0"
assert_contains "$RUNNER_OUT" "$PASS_BANNER" "all passing: prints the success banner"
assert_contains "$RUNNER_OUT" "Suites: 2 passed, 0 failed, 0 skipped." "all passing: counts both suites"
assert_contains "$RUNNER_OUT" "Case skips (Windows Git Bash only): 0" "all passing: reports 0 case skips, since no suite skipped anything"
assert_contains "$RUNNER_OUT" "### Running test_ok_a.sh" "all passing: announces each suite"
rm -rf "$dir"

# 4. Mixed pass + fail: one green suite must not mask a red one.
dir="$(make_fixture_dir)"
make_suite "$dir" "test_ok.sh" 0
make_suite "$dir" "test_zbroken.sh" 1
run_runner "$dir"
assert_eq "1" "$RUNNER_RC" "mixed pass/fail: runner exits non-zero"
assert_not_contains "$RUNNER_OUT" "$PASS_BANNER" "mixed pass/fail: no success banner"
assert_contains "$RUNNER_OUT" "Suites: 1 passed, 1 failed, 0 skipped." "mixed pass/fail: counts both outcomes"
rm -rf "$dir"

# 5. A later-failing suite must not be masked by an earlier passing one, and the
#    runner must keep going rather than stopping at the first result.
dir="$(make_fixture_dir)"
make_suite "$dir" "test_a_ok.sh" 0
make_suite "$dir" "test_b_bad.sh" 1
make_suite "$dir" "test_c_ok.sh" 0
run_runner "$dir"
assert_eq "1" "$RUNNER_RC" "failure in the middle: runner exits non-zero"
assert_contains "$RUNNER_OUT" "ran test_c_ok.sh" "failure in the middle: later suites still run"
assert_contains "$RUNNER_OUT" "Suites: 2 passed, 1 failed, 0 skipped." "failure in the middle: counts are accurate"
rm -rf "$dir"

# 6. Skip semantics: a skipped suite is surfaced and is NOT counted as a pass.
dir="$(make_fixture_dir)"
make_suite "$dir" "test_ok.sh" 0
make_suite "$dir" "test_skipme.sh" "$SKIP_EXIT_CODE" "SKIP: test_skipme.sh — missing definitely-not-a-real-binary"
run_runner "$dir"
assert_eq "0" "$RUNNER_RC" "skipped suite: does not fail the run"
assert_contains "$RUNNER_OUT" "SKIP: test_skipme.sh — missing definitely-not-a-real-binary" "skipped suite: the SKIP line is visible"
assert_contains "$RUNNER_OUT" "Suites: 1 passed, 0 failed, 1 skipped." "skipped suite: counted as a skip, not a pass"
assert_contains "$RUNNER_OUT" "Skipped suites (NOT counted as passes):" "skipped suite: summary calls out skips"
assert_contains "$RUNNER_OUT" "  - test_skipme.sh" "skipped suite: names the skipped suite"
rm -rf "$dir"

# 7. A skip must not mask a real failure.
dir="$(make_fixture_dir)"
make_suite "$dir" "test_skipme.sh" "$SKIP_EXIT_CODE" "SKIP: test_skipme.sh — missing nope"
make_suite "$dir" "test_zbroken.sh" 1
run_runner "$dir"
assert_eq "1" "$RUNNER_RC" "skip + failure: runner still exits non-zero"
assert_not_contains "$RUNNER_OUT" "$PASS_BANNER" "skip + failure: no success banner"
assert_contains "$RUNNER_OUT" "Suites: 0 passed, 1 failed, 1 skipped." "skip + failure: counts both"
rm -rf "$dir"

# 8. If EVERY suite skips, nothing was proven — the run must not report success.
dir="$(make_fixture_dir)"
make_suite "$dir" "test_skip_a.sh" "$SKIP_EXIT_CODE" "SKIP: test_skip_a.sh — missing nope"
make_suite "$dir" "test_skip_b.sh" "$SKIP_EXIT_CODE" "SKIP: test_skip_b.sh — missing nope"
run_runner "$dir"
assert_eq "1" "$RUNNER_RC" "all skipped: runner exits non-zero (nothing executed)"
assert_not_contains "$RUNNER_OUT" "$PASS_BANNER" "all skipped: no success banner"
assert_contains "$RUNNER_OUT" "No worker capability test suites executed" "all skipped: says nothing executed"
rm -rf "$dir"

# 9. An empty test directory must not report success either.
dir="$(make_fixture_dir)"
run_runner "$dir"
assert_eq "1" "$RUNNER_RC" "empty test dir: runner exits non-zero"
assert_not_contains "$RUNNER_OUT" "$PASS_BANNER" "empty test dir: no success banner"
rm -rf "$dir"

# 10. Default discovery (no SQUAD_ACA_TEST_DIR) still resolves to the runner's
#     OWN directory. Copy the real runner next to synthetic suites and run it
#     with the override explicitly unset.
dir="$(make_fixture_dir)"
cp "$RUNNER" "${dir}/run-tests.sh"
mkdir -p "${dir}/lib"
cp "${TEST_DIR}/lib/platform.sh" "${dir}/lib/platform.sh"
make_suite "$dir" "test_ok.sh" 0
make_suite "$dir" "test_zbroken.sh" 1
out="$(env -u SQUAD_ACA_TEST_DIR bash "${dir}/run-tests.sh" 2>&1)"
rc=$?
assert_eq "1" "$rc" "default discovery: finds suites beside the runner and reports failure"
assert_contains "$out" "ran test_ok.sh" "default discovery: ran the co-located passing suite"
assert_contains "$out" "Suites: 1 passed, 1 failed, 0 skipped." "default discovery: counts match the co-located suites"
rm -rf "$dir"

# --- issue #92: a hanging suite must fail, and fail fast, not idle ---------

# 15a. A suite that hangs (never exits) must be killed and counted as a
#      FAILURE, named by suite, once it exceeds its budget — not left to hang
#      the whole runner/job. SQUAD_ACA_TEST_SUITE_TIMEOUT overrides the real
#      120s default so this proves the mechanism in under two seconds.
#      Duration is asserted with BOTH an upper bound (killed near budget, not
#      left to the old 10-minute/6-hour backstop) and a lower bound (it did
#      not report success/failure suspiciously fast, which would mean the
#      hang was never actually exercised) — a pass/fail-only check would let
#      a six-hour timeout falsely pass.
dir="$(make_fixture_dir)"
{
  printf '#!/usr/bin/env bash\n'
  printf 'echo "ran test_hangs.sh"\n'
  printf 'sleep 9999\n'
} > "${dir}/test_hangs.sh"
chmod +x "${dir}/test_hangs.sh"
hang_start=$(date +%s)
out="$(SQUAD_ACA_TEST_DIR="$dir" SQUAD_ACA_TEST_SUITE_TIMEOUT=1 SQUAD_ACA_TEST_SUITE_KILL_GRACE=1 bash "$RUNNER" 2>&1)"
rc=$?
hang_end=$(date +%s)
hang_duration=$((hang_end - hang_start))
assert_eq "1" "$rc" "hanging suite: runner exits non-zero rather than hanging forever"
assert_contains "$out" "ran test_hangs.sh" "hanging suite: the suite's own output before it hung is still visible"
assert_contains "$out" "FAIL: test_hangs.sh did not finish within 1s and was killed" "hanging suite: names the suite that hung, not a generic timeout"
assert_contains "$out" "Suites: 0 passed, 1 failed, 0 skipped." "hanging suite: counted as a failure, not silently dropped"
assert_not_contains "$out" "$PASS_BANNER" "hanging suite: no success banner"
if (( hang_duration < 1 )); then
  echo "FAIL: hanging suite: took ${hang_duration}s, suspiciously fast — the hang may never have actually been exercised (expected >= 1s)"
  TESTS_RUN=$((TESTS_RUN + 1)); TESTS_FAILED=$((TESTS_FAILED + 1))
else
  echo "ok - hanging suite: took at least as long as the configured timeout (${hang_duration}s >= 1s), proving it genuinely hung before being caught"
  TESTS_RUN=$((TESTS_RUN + 1))
fi
if (( hang_duration > 15 )); then
  echo "FAIL: hanging suite: took ${hang_duration}s -- nowhere near the configured 1s+1s bound; a six-hour timeout would also 'pass' a status-only check like this one (expected <= 15s)"
  TESTS_RUN=$((TESTS_RUN + 1)); TESTS_FAILED=$((TESTS_FAILED + 1))
else
  echo "ok - hanging suite: finished in ${hang_duration}s, close to its configured bound rather than a coarse multi-minute/hour backstop"
  TESTS_RUN=$((TESTS_RUN + 1))
fi
rm -rf "$dir"

# 15b. A hang must not mask a later suite's own real result — the runner keeps
#      going past a killed suite rather than stopping.
dir="$(make_fixture_dir)"
{
  printf '#!/usr/bin/env bash\n'
  printf 'sleep 9999\n'
} > "${dir}/test_a_hangs.sh"
chmod +x "${dir}/test_a_hangs.sh"
make_suite "$dir" "test_b_ok.sh" 0
out="$(SQUAD_ACA_TEST_DIR="$dir" SQUAD_ACA_TEST_SUITE_TIMEOUT=1 bash "$RUNNER" 2>&1)"
rc=$?
assert_eq "1" "$rc" "hang then pass: runner still exits non-zero overall"
assert_contains "$out" "ran test_b_ok.sh" "hang then pass: the suite after the hang still runs"
assert_contains "$out" "Suites: 1 passed, 1 failed, 0 skipped." "hang then pass: both outcomes are counted correctly"
rm -rf "$dir"

# --- lib/deps.sh contract ---------------------------------------------------

# 11. A missing dependency produces a visible SKIP line and the skip exit code.
dir="$(make_fixture_dir)"
{
  printf '#!/usr/bin/env bash\n'
  printf 'source "%s"\n' "$DEPS_LIB"
  printf 'require_deps definitely-not-a-real-binary-9999\n'
  printf 'echo "SHOULD NOT REACH HERE"\n'
} > "${dir}/test_needs_missing.sh"
out="$(bash "${dir}/test_needs_missing.sh" 2>&1)"
rc=$?
assert_eq "$SKIP_EXIT_CODE" "$rc" "require_deps: missing dep exits with the skip code (77)"
assert_contains "$out" "SKIP: test_needs_missing.sh — missing definitely-not-a-real-binary-9999" "require_deps: prints a visible SKIP naming suite and dep"
assert_not_contains "$out" "SHOULD NOT REACH HERE" "require_deps: missing dep stops the suite immediately"
rm -rf "$dir"

# 12. Present dependencies are a silent no-op — the suite runs normally.
dir="$(make_fixture_dir)"
{
  printf '#!/usr/bin/env bash\n'
  printf 'source "%s"\n' "$DEPS_LIB"
  printf 'require_deps bash\n'
  printf 'echo "suite body ran"\n'
} > "${dir}/test_needs_bash.sh"
out="$(bash "${dir}/test_needs_bash.sh" 2>&1)"
rc=$?
assert_eq "0" "$rc" "require_deps: satisfied deps exit 0"
assert_contains "$out" "suite body ran" "require_deps: satisfied deps run the suite body"
assert_not_contains "$out" "SKIP:" "require_deps: satisfied deps emit no SKIP line"
rm -rf "$dir"

# 13. Multiple missing deps are reported together on one SKIP line.
dir="$(make_fixture_dir)"
{
  printf '#!/usr/bin/env bash\n'
  printf 'source "%s"\n' "$DEPS_LIB"
  printf 'require_deps bash no-such-tool-a no-such-tool-b\n'
} > "${dir}/test_needs_many.sh"
out="$(bash "${dir}/test_needs_many.sh" 2>&1)"
assert_contains "$out" "missing no-such-tool-a no-such-tool-b" "require_deps: reports every missing dep, ignoring present ones"
rm -rf "$dir"

# 14. End to end through the runner: a dependency-driven skip is surfaced by the
#     runner's summary and is not counted as a pass.
dir="$(make_fixture_dir)"
{
  printf '#!/usr/bin/env bash\n'
  printf 'source "%s"\n' "$DEPS_LIB"
  printf 'require_deps definitely-not-a-real-binary-9999\n'
} > "${dir}/test_dep_skip.sh"
make_suite "$dir" "test_ok.sh" 0
run_runner "$dir"
assert_eq "0" "$RUNNER_RC" "dep skip via runner: run is not failed by a skip"
assert_contains "$RUNNER_OUT" "SKIP: test_dep_skip.sh — missing definitely-not-a-real-binary-9999" "dep skip via runner: SKIP line reaches the runner output"
assert_contains "$RUNNER_OUT" "Suites: 1 passed, 0 failed, 1 skipped." "dep skip via runner: skip is not counted as a pass"
rm -rf "$dir"

# --- lib/assert.sh suites must exit non-zero when an assertion fails --------

# lib/assert.sh only COUNTS failures; the exit status comes from test_summary.
# A suite that sources it and never reaches test_summary prints FAIL lines and
# still exits 0, which the runner correctly reads as a pass -- the runner only
# has the exit code. test_squad_pr_content.sh shipped like that (21 failing
# assertions, exit 0). So this is checked structurally: the suite's final
# statement must be test_summary, or test_squad_hub.sh's own equivalent.

# suite_sources_assert <file>: the suite sources lib/assert.sh.
suite_sources_assert() {
  grep -q -E '^[[:space:]]*(source|\.)[[:space:]].*lib/assert\.sh' "$1"
}

# suite_last_statement <file>: the last line that is neither blank nor a comment.
suite_last_statement() {
  grep -v -E '^[[:space:]]*(#|$)' "$1" | tail -n 1 | sed -e 's/[[:space:]]*$//'
}

# suite_ends_in_failure_exit <file>: succeeds when the suite's last statement
# turns the assertion counters into its exit status.
suite_ends_in_failure_exit() {
  local last
  last="$(suite_last_statement "$1")"
  [[ "$last" == 'test_summary' || "$last" == 'exit $(( TESTS_FAILED > 0 ? 1 : 0 ))' ]]
}

# make_assert_suite <dir> <name> [footer]
# Writes a synthetic suite that sources the REAL lib/assert.sh, runs one
# passing and one deliberately failing assertion, then appends <footer>.
make_assert_suite() {
  local dir="$1" name="$2" footer="${3:-}"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'source "%s"\n' "${TEST_DIR}/lib/assert.sh"
    printf 'echo "== %s =="\n' "$name"
    printf 'assert_eq "same" "same" "a passing assertion"\n'
    printf 'assert_eq "expected" "actual" "a deliberately failing assertion"\n'
    if [[ -n "$footer" ]]; then printf '%s\n' "$footer"; fi
  } > "${dir}/${name}"
  chmod +x "${dir}/${name}"
}

# 16a. With test_summary as its footer, a failing assertion fails the suite --
#      directly and through the real runner.
dir="$(make_fixture_dir)"
make_assert_suite "$dir" "test_footer.sh" "test_summary"
out="$(bash "${dir}/test_footer.sh" 2>&1)"
rc=$?
assert_eq "1" "$rc" "assert.sh suite with test_summary: a failing assertion exits 1"
assert_contains "$out" "FAIL: a deliberately failing assertion" "assert.sh suite with test_summary: the FAIL line is printed"
assert_contains "$out" "2 assertions run, 1 failed." "assert.sh suite with test_summary: the summary counts the failure"
run_runner "$dir"
assert_eq "1" "$RUNNER_RC" "assert.sh suite with test_summary: the runner exits non-zero"
assert_contains "$RUNNER_OUT" "Suites: 0 passed, 1 failed, 0 skipped." "assert.sh suite with test_summary: the runner counts it as failed"
assert_eq "0" "$(suite_ends_in_failure_exit "${dir}/test_footer.sh" && echo 0 || echo 1)" "assert.sh suite with test_summary: accepted by the footer check"
rm -rf "$dir"

# 16b. test_squad_hub.sh's own footer is a recognised failure exit too.
dir="$(make_fixture_dir)"
make_assert_suite "$dir" "test_custom.sh" 'exit $(( TESTS_FAILED > 0 ? 1 : 0 ))'
bash "${dir}/test_custom.sh" >/dev/null 2>&1
assert_eq "1" "$?" "assert.sh suite with the squad-hub footer: a failing assertion exits 1"
assert_eq "0" "$(suite_ends_in_failure_exit "${dir}/test_custom.sh" && echo 0 || echo 1)" "assert.sh suite with the squad-hub footer: accepted by the footer check"
rm -rf "$dir"

# 16c. Scratch mutants. Each one is a genuinely false green -- it prints FAIL
#      and still exits 0 -- and must be refused by the footer check.
dir="$(make_fixture_dir)"
make_assert_suite "$dir" "test_dropped.sh"
make_assert_suite "$dir" "test_commented.sh" "# test_summary"
make_assert_suite "$dir" "test_buried.sh" "$(printf 'test_summary\nassert_eq "a" "a" "after the footer, so it never runs"')"
for mutant in test_dropped.sh test_commented.sh; do
  out="$(bash "${dir}/${mutant}" 2>&1)"
  rc=$?
  assert_eq "0" "$rc" "mutant ${mutant}: a failing assertion still exits 0 (a real false green)"
  assert_contains "$out" "FAIL: a deliberately failing assertion" "mutant ${mutant}: it printed the FAIL line"
done
for mutant in test_dropped.sh test_commented.sh test_buried.sh; do
  assert_eq "1" "$(suite_ends_in_failure_exit "${dir}/${mutant}" && echo 0 || echo 1)" "mutant ${mutant}: refused by the footer check"
done
rm -rf "$dir"

# 16d. Every real suite that sources lib/assert.sh ends in a failure exit.
no_footer=()
checked=0
for suite_file in "${TEST_DIR}"/test_*.sh; do
  suite_sources_assert "$suite_file" || continue
  checked=$((checked + 1))
  suite_ends_in_failure_exit "$suite_file" || no_footer+=("$(basename "$suite_file")")
done
assert_eq "0" "$(suite_sources_assert "${TEST_DIR}/test_run_tests.sh" && echo 0 || echo 1)" "footer check: recognises a suite that sources lib/assert.sh (this one)"
assert_ne "0" "$checked" "footer check: found assert.sh suites to check (${checked})"
assert_eq "" "${no_footer[*]:-}" \
  "every suite that sources lib/assert.sh exits non-zero on a failed assertion (no failure exit: ${no_footer[*]:-none})"

# --- Windows Git Bash skips (issue #170) ------------------------------------
# `uname` is stubbed through PATH, so these run the same on Linux, WSL and Git
# Bash: the guard is proven by what it does for each kernel name, not by
# whichever host happens to run the suite.

# make_uname_stub <kernel> -> prints a directory whose `uname` reports <kernel>.
make_uname_stub() {
  local stub="${TEST_TMP_ROOT}/uname-stub-$$-${RANDOM}"
  mkdir -p "$stub"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "%s"\n' "$1" > "${stub}/uname"
  chmod +x "${stub}/uname"
  printf '%s\n' "$stub"
}

# as_kernel <kernel> <bash-snippet> -> runs the snippet with lib/assert.sh
# sourced and `uname` reporting <kernel>.
as_kernel() {
  local stub
  stub="$(make_uname_stub "$1")"
  PATH="${stub}:${PATH}" bash -c "source '${TEST_DIR}/lib/assert.sh'; $2" 2>&1
}

for kernel in Linux Darwin FreeBSD; do
  assert_eq "no" "$(as_kernel "$kernel" 'is_windows_git_bash && echo yes || echo no')" \
    "is_windows_git_bash: '${kernel}' is NOT Windows Git Bash, so no skip can fire there"
done
for kernel in MINGW64_NT-10.0-26300 MINGW32_NT-6.3 MSYS_NT-10.0-19045 CYGWIN_NT-10.0; do
  assert_eq "yes" "$(as_kernel "$kernel" 'is_windows_git_bash && echo yes || echo no')" \
    "is_windows_git_bash: '${kernel}' is Windows Git Bash / MSYS / Cygwin"
done
assert_eq "no" "$(as_kernel "" 'is_windows_git_bash && echo yes || echo no')" \
  "is_windows_git_bash: an empty uname is not Windows -- an unknown host runs the original assertions"
assert_eq "no" "$(MINGW=1 MSYSTEM=MINGW64 OSTYPE=msys as_kernel Linux 'is_windows_git_bash && echo yes || echo no')" \
  "is_windows_git_bash: MSYSTEM/OSTYPE in the environment do not turn a skip on; only uname does"

out="$(as_kernel Linux 'if is_windows_git_bash; then skip_case "no real symlinks" "the symlink case"; else assert_eq a a "the original assertion ran"; fi; echo "run=${TESTS_RUN} skipped=${TESTS_SKIPPED}"')"
assert_contains "$out" "ok - the original assertion ran" "Linux: a guarded case runs its original assertion"
assert_not_contains "$out" "SKIP" "Linux: a guarded case prints no SKIP line"
assert_contains "$out" "run=1 skipped=0" "Linux: nothing is counted as skipped"

out="$(as_kernel Linux 'skip_case "no real symlinks" "the symlink case"; echo "failed=${TESTS_FAILED} skipped=${TESTS_SKIPPED}"')"
assert_contains "$out" "FAIL: skip_case (no real symlinks) was reached on a host that is not Windows Git Bash" "Linux: an UNGUARDED skip_case fails loudly instead of hiding the case"
assert_contains "$out" "failed=1 skipped=0" "Linux: an unguarded skip_case counts as a failure, never a skip"

out="$(as_kernel MINGW64_NT-10.0-26300 'if is_windows_git_bash; then skip_case "no real symlinks" "the symlink case"; else assert_eq a a "the original assertion ran"; fi; echo "run=${TESTS_RUN} skipped=${TESTS_SKIPPED} failed=${TESTS_FAILED}"')"
assert_contains "$out" "SKIP (no real symlinks, Windows Git Bash): the symlink case" "Git Bash: the skip line names the reason and the platform"
assert_not_contains "$out" "the original assertion ran" "Git Bash: the guarded original assertion does not run"
assert_contains "$out" "run=0 skipped=1 failed=0" "Git Bash: the skip is counted as a skip, not as an assertion or a failure"

out="$(as_kernel MINGW64_NT-10.0-26300 'assert_eq a a "x"; skip_case "no POSIX file modes" "mode case"; test_summary')"
assert_contains "$out" "1 assertions run, 0 failed." "test_summary: the assertion line keeps its exact wording when cases were skipped"
assert_contains "$out" "1 cases skipped (environment-dependent, Windows Git Bash only)." "test_summary: reports how many cases were skipped"
out="$(as_kernel Linux 'assert_eq a a "x"; test_summary')"
assert_not_contains "$out" "skipped" "test_summary: a Linux run reports no skips at all"

# make_guarded_suite <dir> <name> [extra-statement] -> a suite with one guarded case.
make_guarded_suite() {
  local dir="$1" name="$2" extra="${3:-}"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'source "%s"\n' "${TEST_DIR}/lib/assert.sh"
    printf 'if is_windows_git_bash; then\n'
    printf '  skip_case "no real symlinks" "the symlink case"\n'
    printf 'else\n'
    printf '  assert_eq "linux" "linux" "the guarded case ran its original assertion"\n'
    printf 'fi\n'
    printf 'assert_eq "same" "same" "an unguarded assertion"\n'
    if [[ -n "$extra" ]]; then printf '%s\n' "$extra"; fi
    printf 'test_summary\n'
  } > "${dir}/${name}"
  chmod +x "${dir}/${name}"
}

# run_runner_as <kernel> <fixture-dir> -> sets RUNNER_OUT and RUNNER_RC.
run_runner_as() {
  local stub
  stub="$(make_uname_stub "$1")"
  RUNNER_OUT="$(PATH="${stub}:${PATH}" SQUAD_ACA_TEST_DIR="$2" bash "$RUNNER" 2>&1)"
  RUNNER_RC=$?
}

dir="$(make_fixture_dir)"
make_guarded_suite "$dir" "test_guarded.sh"
run_runner_as MINGW64_NT-10.0-26300 "$dir"
assert_eq "0" "$RUNNER_RC" "runner on Git Bash: a skipped case does not fail the run"
assert_contains "$RUNNER_OUT" "SKIP (no real symlinks, Windows Git Bash): the symlink case" "runner on Git Bash: the SKIP line reaches the output"
assert_contains "$RUNNER_OUT" "Suites: 1 passed, 0 failed, 0 skipped." "runner on Git Bash: the suite summary line keeps its exact format"
assert_contains "$RUNNER_OUT" "Case skips (Windows Git Bash only): 1" "runner on Git Bash: the skipped case is counted"
run_runner_as Linux "$dir"
assert_eq "0" "$RUNNER_RC" "runner on Linux: the same suite passes"
assert_contains "$RUNNER_OUT" "the guarded case ran its original assertion" "runner on Linux: the guarded case ran"
assert_not_contains "$RUNNER_OUT" "SKIP (" "runner on Linux: no SKIP line is printed"
assert_contains "$RUNNER_OUT" "Case skips (Windows Git Bash only): 0" "runner on Linux: reports 0 case skips explicitly"
rm -rf "$dir"

dir="$(make_fixture_dir)"
make_guarded_suite "$dir" "test_guarded_fails.sh" 'assert_eq "expected" "actual" "a real failure beside the skip"'
run_runner_as MINGW64_NT-10.0-26300 "$dir"
assert_eq "1" "$RUNNER_RC" "runner on Git Bash: a skip never masks a real failure (exit status)"
assert_contains "$RUNNER_OUT" "Suites: 0 passed, 1 failed, 0 skipped." "runner on Git Bash: a skip never masks a real failure (count)"
assert_contains "$RUNNER_OUT" "Case skips (Windows Git Bash only): 1" "runner on Git Bash: the skip is still reported beside the failure"
rm -rf "$dir"

# Whole-suite skip: exit 77 on Git Bash (a skipped suite), a loud failure anywhere else.
dir="$(make_fixture_dir)"
{
  printf '#!/usr/bin/env bash\n'
  printf 'source "%s"\n' "${TEST_DIR}/lib/platform.sh"
  printf 'if is_windows_git_bash; then skip_suite "no POSIX file modes" "needs a 0700 work directory"; fi\n'
  printf 'echo "the suite body ran"\n'
  printf 'exit 0\n'
} > "${dir}/test_posix_only.sh"
run_runner_as MINGW64_NT-10.0-26300 "$dir"
assert_contains "$RUNNER_OUT" "SKIP (no POSIX file modes, Windows Git Bash): test_posix_only.sh — needs a 0700 work directory" "skip_suite on Git Bash: prints the SKIP line naming the suite"
assert_not_contains "$RUNNER_OUT" "the suite body ran" "skip_suite on Git Bash: the body does not run"
assert_contains "$RUNNER_OUT" "Suites: 0 passed, 0 failed, 1 skipped." "skip_suite on Git Bash: counted as a skipped suite, not a pass"
assert_contains "$RUNNER_OUT" "Case skips (Windows Git Bash only): 0" "skip_suite on Git Bash: the suite skip is not double-counted as a case skip"
run_runner_as Linux "$dir"
assert_contains "$RUNNER_OUT" "the suite body ran" "skip_suite on Linux: the suite body runs"
assert_contains "$RUNNER_OUT" "Suites: 1 passed, 0 failed, 0 skipped." "skip_suite on Linux: counted as a pass"
rm -rf "$dir"

dir="$(make_fixture_dir)"
{
  printf '#!/usr/bin/env bash\n'
  printf 'source "%s"\n' "${TEST_DIR}/lib/platform.sh"
  printf 'skip_suite "no POSIX file modes" "unguarded call"\n'
} > "${dir}/test_unguarded.sh"
run_runner_as Linux "$dir"
assert_eq "1" "$RUNNER_RC" "skip_suite on Linux: an UNGUARDED call fails the run instead of hiding the suite"
assert_contains "$RUNNER_OUT" "FAIL: skip_suite (no POSIX file modes) was reached on a host that is not Windows Git Bash" "skip_suite on Linux: says why it refused to skip"
rm -rf "$dir"

# --- Per-suite timeout default (issue #170) ---------------------------------
# Windows Git Bash runs the same suites several times slower than Linux (the
# full-suite run killed test_model_pin.sh at 120s although it passes in 131s),
# so with no override it defaults to 300s; Linux/CI keep 120s; an explicit
# SQUAD_ACA_TEST_SUITE_TIMEOUT wins on every host. The runner prints the
# effective value in its summary, which is read from the variable the watchdog
# loop itself compares against, so these run the real runner end to end.

# run_runner_timeout_as <kernel> <fixture-dir> [timeout] -> sets RUNNER_OUT and RUNNER_RC.
# Without <timeout> SQUAD_ACA_TEST_SUITE_TIMEOUT is UNSET, even if the caller's
# environment has it; with it (including an empty string) the variable is set.
run_runner_timeout_as() {
  local stub
  stub="$(make_uname_stub "$1")"
  if [[ $# -ge 3 ]]; then
    RUNNER_OUT="$(PATH="${stub}:${PATH}" SQUAD_ACA_TEST_DIR="$2" SQUAD_ACA_TEST_SUITE_TIMEOUT="$3" bash "$RUNNER" 2>&1)"
  else
    RUNNER_OUT="$(unset SQUAD_ACA_TEST_SUITE_TIMEOUT; PATH="${stub}:${PATH}" SQUAD_ACA_TEST_DIR="$2" bash "$RUNNER" 2>&1)"
  fi
  RUNNER_RC=$?
}

dir="$(make_fixture_dir)"
make_suite "$dir" "test_ok.sh" 0
run_runner_timeout_as MINGW64_NT-10.0-26300 "$dir"
assert_eq "0" "$RUNNER_RC" "timeout on Git Bash, variable unset: the run passes"
assert_contains "$RUNNER_OUT" "Per-suite timeout: 300s (Windows Git Bash default)" "timeout on Git Bash, variable unset: defaults to 300s and says why"
assert_contains "$RUNNER_OUT" "Suites: 1 passed, 0 failed, 0 skipped." "timeout on Git Bash: the Suites: line keeps its exact format"
run_runner_timeout_as MINGW64_NT-10.0-26300 "$dir" ""
assert_contains "$RUNNER_OUT" "Per-suite timeout: 300s (Windows Git Bash default)" "timeout on Git Bash, variable set but empty: treated as unset, defaults to 300s"
run_runner_timeout_as Linux "$dir"
assert_eq "0" "$RUNNER_RC" "timeout on Linux, variable unset: the run passes"
assert_contains "$RUNNER_OUT" "Per-suite timeout: 120s (default)" "timeout on Linux, variable unset: stays at 120s"
assert_not_contains "$RUNNER_OUT" "300s" "timeout on Linux, variable unset: the Windows default does not leak in"
assert_contains "$RUNNER_OUT" "Suites: 1 passed, 0 failed, 0 skipped." "timeout on Linux: the Suites: line keeps its exact format"
run_runner_timeout_as Linux "$dir" ""
assert_contains "$RUNNER_OUT" "Per-suite timeout: 120s (default)" "timeout on Linux, variable set but empty: treated as unset, stays at 120s"
run_runner_timeout_as MINGW64_NT-10.0-26300 "$dir" 45
assert_contains "$RUNNER_OUT" "Per-suite timeout: 45s (SQUAD_ACA_TEST_SUITE_TIMEOUT)" "timeout on Git Bash, explicit 45: the explicit value wins over the Windows default"
run_runner_timeout_as Linux "$dir" 600
assert_contains "$RUNNER_OUT" "Per-suite timeout: 600s (SQUAD_ACA_TEST_SUITE_TIMEOUT)" "timeout on Linux, explicit 600: the explicit value wins over the 120s default"
rm -rf "$dir"

# The explicit value is also what the watchdog enforces on Git Bash, not just
# what is printed: a hang is killed at 1s rather than waiting out the 300s default.
dir="$(make_fixture_dir)"
{
  printf '#!/usr/bin/env bash\n'
  printf 'sleep 9999\n'
} > "${dir}/test_hangs.sh"
chmod +x "${dir}/test_hangs.sh"
stub="$(make_uname_stub MINGW64_NT-10.0-26300)"
hang_start=$(date +%s)
out="$(PATH="${stub}:${PATH}" SQUAD_ACA_TEST_DIR="$dir" SQUAD_ACA_TEST_SUITE_TIMEOUT=1 SQUAD_ACA_TEST_SUITE_KILL_GRACE=1 bash "$RUNNER" 2>&1)"
hang_duration=$(( $(date +%s) - hang_start ))
assert_contains "$out" "FAIL: test_hangs.sh did not finish within 1s and was killed" "timeout on Git Bash, explicit 1: the watchdog enforces the explicit value, not the 300s default"
assert_contains "$out" "Per-suite timeout: 1s (SQUAD_ACA_TEST_SUITE_TIMEOUT)" "timeout on Git Bash, explicit 1: the summary reports the value that was enforced"
if (( hang_duration > 15 )); then
  echo "FAIL: timeout on Git Bash, explicit 1: the hang took ${hang_duration}s to be killed -- the Windows default overrode the explicit value (expected <= 15s)"
  TESTS_RUN=$((TESTS_RUN + 1)); TESTS_FAILED=$((TESTS_FAILED + 1))
else
  echo "ok - timeout on Git Bash, explicit 1: the hang was killed in ${hang_duration}s, far inside the 300s default"
  TESTS_RUN=$((TESTS_RUN + 1))
fi
rm -rf "$dir"

# 15. The synthetic fixtures must never leak into the real test directory.
leaked="$(find "$TEST_DIR" -maxdepth 1 -name 'test_ok*.sh' -o -maxdepth 1 -name 'test_boom.sh' | wc -l | tr -d ' ')"
assert_eq "0" "$leaked" "cleanup: no synthetic suite is left in worker/tests/"

test_summary
