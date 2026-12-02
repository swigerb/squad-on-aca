#!/usr/bin/env bash
# Issue #177: telemetry-smoke must fail when OTLP export is rejected. Runs the
# REAL generated telemetry-smoke.mjs (extracted from worker/entrypoint.sh)
# against stub @opentelemetry packages whose behaviour is chosen by STUB_MODE,
# so the swallowed-shutdown regression cannot return unnoticed.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKER_DIR="$(cd "${TEST_DIR}/.." && pwd)"
ENTRYPOINT="${SQUAD_ENTRYPOINT_UNDER_TEST:-${WORKER_DIR}/entrypoint.sh}"

TEST_TMP_ROOT="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/squad-telemetry-smoke-test.XXXXXXXXXXXX")" || {
  echo "FAIL: could not create a private work directory"
  exit 1
}
trap 'rm -rf "$TEST_TMP_ROOT"' EXIT

# shellcheck source=lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"
# shellcheck source=lib/deps.sh
source "${TEST_DIR}/lib/deps.sh"
require_deps node sed grep

echo "== telemetry-smoke fails on rejected OTLP export (issue #177) =="

work="$TEST_TMP_ROOT"
sed -n "/cat > telemetry-smoke.mjs <<'NODE'/,/^NODE\$/p" "$ENTRYPOINT" | sed '1d;$d' > "$work/telemetry-smoke.mjs"
grep -q 'new NodeSDK' "$work/telemetry-smoke.mjs" || { echo "FAIL: could not extract telemetry-smoke script"; exit 1; }

stub() { # stub <package> <source>
  mkdir -p "$work/node_modules/$1"
  printf '{"name":"%s","version":"0.0.0","type":"module","main":"index.js"}\n' "$1" > "$work/node_modules/$1/package.json"
  printf '%s\n' "$2" > "$work/node_modules/$1/index.js"
}

stub @opentelemetry/api '
let logger;
export const diag = { setLogger: l => { logger = l; globalThis.__diag = l; } };
export const DiagLogLevel = { ERROR: 30 };
export const SeverityNumber = { INFO: 9 };
const span = { setAttribute() {}, addEvent() {}, end() {} };
export const trace = { getTracer: () => ({ startActiveSpan: (_n, fn) => fn(span) }) };
export const metrics = { getMeter: () => ({ createCounter: () => ({ add() {} }) }) };
export const logs = { getLogger: () => ({ emit() {} }) };'
stub @opentelemetry/sdk-node '
export class NodeSDK {
  async start() {}
  async shutdown() {
    const mode = process.env.STUB_MODE;
    if (mode === "shutdown-reject") throw new Error("Unauthorized");
    if (mode === "diag-error") globalThis.__diag.error("OTLPExporterError: Unauthorized");
  }
}'
stub @opentelemetry/sdk-metrics 'export class PeriodicExportingMetricReader {}'
stub @opentelemetry/sdk-logs 'export class SimpleLogRecordProcessor {}'
stub @opentelemetry/exporter-trace-otlp-proto 'export class OTLPTraceExporter {}'
stub @opentelemetry/exporter-metrics-otlp-proto 'export class OTLPMetricExporter {}'
stub @opentelemetry/exporter-logs-otlp-proto 'export class OTLPLogExporter {}'

run_smoke() {
  (cd "$work" && STUB_MODE="$1" ASPIRE_OTLP_HTTP_ENDPOINT=http://127.0.0.1:1 timeout 30 node telemetry-smoke.mjs >out.txt 2>&1)
}

run_smoke ok
assert_eq 0 "$?" "successful export exits 0"

run_smoke shutdown-reject
assert_ne 0 "$?" "rejected sdk.shutdown() exits non-zero"
assert_contains "$(cat "$work/out.txt")" "shutdown failed: Unauthorized" "shutdown rejection is still reported"

run_smoke diag-error
assert_ne 0 "$?" "export error reported through the OTel diag logger exits non-zero"

# The case branch must stop before the success log when the script fails.
branch="$(sed -n '/^  telemetry-smoke)/,/^    ;;/p' "$ENTRYPOINT")"
assert_contains "$branch" 'if ! node telemetry-smoke.mjs; then' "case branch checks the node exit status"
fail_line="$(grep -n 'exit 1' <<<"${branch#*if ! node telemetry-smoke.mjs}" | head -1 | cut -d: -f1)"
assert_ne "" "$fail_line" "case branch exits 1 on a failed smoke"
if grep -qE 'sdk\.shutdown\(\)\.catch' "$ENTRYPOINT"; then
  TESTS_RUN=$((TESTS_RUN + 1)); TESTS_FAILED=$((TESTS_FAILED + 1))
  echo "FAIL: sdk.shutdown() rejection is swallowed again"
fi

test_summary
