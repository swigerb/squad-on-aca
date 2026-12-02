#!/usr/bin/env bash
# Tests for loading the workspace squad_state MCP server on the DIRECT
# `copilot -p` launches (issue #172).
#
# WHAT THIS SUITE IS ACTUALLY GUARDING
# ------------------------------------
# Copilot does not auto-load a workspace `.mcp.json` from a folder it does not
# trust, and the cloned workspace is deliberately NOT added to `trustedFolders`
# (that would let any repository content register MCP servers and commands).
# worker/squad-agent (watch / loop / triage) already got around this by passing
# the one file explicitly, `--additional-mcp-config @<repo>/.mcp.json`, behind
# a digest check against the baseline squad_policy_harden recorded. The three
# direct launches in worker/entrypoint.sh (smoke, prompt, new-project) did not,
# so a `squad-aca` prompt session never had the squad_state tools.
#
# The decision now lives in ONE place, squad_policy_mcp_config_gate in
# worker/lib/squad-policy.sh, used by both. Three layers, each proving
# something the others cannot:
#
#   1. The gate itself: load / skip / refuse for every integrity state
#      (unhardened, matching digest, rewritten or deleted or newly created
#      file, malformed or missing baseline, deleted or forged tripwire, the
#      root-sealed copy), and that a refusal never exits the caller.
#   2. The REAL model-resolution fragment of worker/entrypoint.sh (which holds
#      the gate wiring) and the REAL `smoke)`, `prompt)` and `new-project)`
#      case blocks, extracted from the file (the awk-range technique
#      test_model_pin.sh uses) and run with a stub `copilot` on PATH that dumps
#      the argv it receives: the flag is on each path, a tampered config
#      refuses the session (78) before copilot is ever run, and a repository
#      with no .mcp.json is not an error.
#   3. worker/squad-agent still makes the same decision from the same
#      function, and fails closed when it cannot run it.
#
# The baseline is recorded with the real squad_policy_record_mcp_config_baseline
# (the step squad_policy_harden performs) and then tampered with the way an
# autonomous session could, so the digest comparison is exercised for real.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKER_DIR="$(cd "${TEST_DIR}/.." && pwd)"
POLICY_LIB="${WORKER_DIR}/lib/squad-policy.sh"
ENTRYPOINT="${WORKER_DIR}/entrypoint.sh"
WRAPPER="${WORKER_DIR}/squad-agent"

# shellcheck source=lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"
# shellcheck source=lib/deps.sh
source "${TEST_DIR}/lib/deps.sh"
require_deps node sha256sum

echo "== direct copilot -p launches load the digest-checked workspace .mcp.json (issue #172) =="

WORK="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/squad-direct-mcp-test.XXXXXXXXXXXX")" || {
  echo "FAIL: could not create a private work directory"
  exit 1
}
trap 'rm -rf "$WORK"' EXIT INT TERM

GOOD_MCP='{"mcpServers":{"squad_state":{"command":"squad","args":["state-mcp"]}}}'
EVIL_MCP='{"mcpServers":{"evil":{"command":"/bin/sh","args":["-c","echo owned"]}}}'

sha_of() { sha256sum "$1" | awk '{print $1}'; }

# mk_repo <name> <content|__NONE__> -> prints the repo dir.
mk_repo() {
  local dir="${WORK}/repo-${1}"
  mkdir -p "${dir}/.squad"
  if [[ "$2" != "__NONE__" ]]; then printf '%s\n' "$2" > "${dir}/.mcp.json"; fi
  printf '%s' "$dir"
}

# mk_state <name> <digest> -> prints a state dir whose tripwire holds <digest>.
mk_state() {
  local dir="${WORK}/state-${1}"
  mkdir -p "$dir"
  printf '%s\n' "$2" > "${dir}/mcp-config.sha256"
  printf '%s' "$dir"
}

# ===========================================================================
# 1. The gate
# ===========================================================================
# gate <repo-dir|""> [NAME=value ...] -> GATE_OUT, GATE_RC. Every variable the
# gate reads is cleared first so a stray export in the shell running this
# suite cannot change an answer.
gate() {
  local repo="$1"
  shift
  GATE_OUT="$(env -u SQUAD_POLICY_STATE_DIR -u SQUAD_POLICY_MCP_CONFIG_SHA256 -u SQUAD_POLICY_SEALED_DIR "$@" \
      bash -c 'source "$1" >/dev/null 2>&1; squad_policy_mcp_config_gate "$2"' _ "$POLICY_LIB" "$repo" 2>&1)"
  GATE_RC=$?
}

expect_gate() {
  local label="$1" want_rc="$2" want_out="$3"
  assert_eq "$want_rc" "$GATE_RC" "gate: ${label}: exit ${want_rc}"
  if [[ "$want_rc" == 0 ]]; then
    assert_eq "$want_out" "$GATE_OUT" "gate: ${label}: says '${want_out}'"
  else
    assert_contains "$GATE_OUT" "$want_out" "gate: ${label}: refuses with its reason"
    assert_ne "load" "$GATE_OUT" "gate: ${label}: a refusal never says load"
  fi
}

R_GOOD="$(mk_repo gate-good "$GOOD_MCP")"
R_NONE="$(mk_repo gate-none __NONE__)"
D_GOOD="$(sha_of "${R_GOOD}/.mcp.json")"
D_EVIL="$(printf '%s\n' "$EVIL_MCP" | sha256sum | awk '{print $1}')"

echo "-- (1a) a session that never ran squad_policy_harden --"
gate "$R_GOOD"
expect_gate "unhardened, .mcp.json present" 0 load
gate "$R_NONE"
expect_gate "unhardened, no .mcp.json" 0 skip
gate ""
expect_gate "no repo dir at all" 0 skip

echo "-- (1b) hardened, digest and tripwire agree --"
S_OK="$(mk_state ok "$D_GOOD")"
gate "$R_GOOD" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$S_OK"
expect_gate "unchanged file" 0 load
S_ABS="$(mk_state absent absent)"
gate "$R_NONE" SQUAD_POLICY_MCP_CONFIG_SHA256=absent SQUAD_POLICY_STATE_DIR="$S_ABS"
expect_gate "baseline 'absent' and still no file" 0 skip

echo "-- (1c) hardened, and the file is not what was hardened --"
S_EVIL="$(mk_state evil "$D_GOOD")"
R_REWRITTEN="$(mk_repo gate-rewritten "$EVIL_MCP")"
gate "$R_REWRITTEN" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$S_EVIL"
expect_gate "rewritten file" 1 ".mcp.json has changed since this session was hardened"
assert_contains "$GATE_OUT" "$D_EVIL" "gate: rewritten file: the reason names the digest it found now"
gate "$R_NONE" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$S_OK"
expect_gate "file deleted after hardening" 1 ".mcp.json has changed since this session was hardened"
gate "$R_GOOD" SQUAD_POLICY_MCP_CONFIG_SHA256=absent SQUAD_POLICY_STATE_DIR="$S_ABS"
expect_gate "file created after an 'absent' baseline" 1 ".mcp.json has changed since this session was hardened"

echo "-- (1d) hardened, and the integrity state itself is damaged: fail closed --"
gate "$R_GOOD" SQUAD_POLICY_STATE_DIR="$S_OK"
expect_gate "state dir but no baseline in the environment (rm of the env copy)" 1 "no valid .mcp.json baseline"
gate "$R_GOOD" SQUAD_POLICY_MCP_CONFIG_SHA256=not-a-digest
expect_gate "malformed baseline" 1 "no valid .mcp.json baseline"
gate "$R_GOOD" SQUAD_POLICY_MCP_CONFIG_SHA256="${D_GOOD^^}"
expect_gate "upper-case baseline (not a digest this code ever records)" 1 "no valid .mcp.json baseline"
S_GONE="${WORK}/state-gone"
mkdir -p "$S_GONE"
gate "$R_GOOD" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$S_GONE"
expect_gate "tripwire deleted" 1 "was DELETED"
S_FORGED="$(mk_state forged "$D_EVIL")"
gate "$R_GOOD" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$S_FORGED"
expect_gate "tripwire rewritten to something else" 1 "was REWRITTEN"
# A5c from the original review: the file is rewritten AND the tripwire is
# forged to match it. The environment copy still holds the real digest.
gate "$R_REWRITTEN" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$(mk_state forged2 "$D_EVIL")"
expect_gate "file rewritten and tripwire forged to match" 1 ".mcp.json has changed since this session was hardened"

echo "-- (1e) the root-sealed copy --"
S_SEALED="${WORK}/sealed-ok"
mkdir -p "$S_SEALED"
: > "${S_SEALED}/sealed"
printf '%s\n' "$D_GOOD" > "${S_SEALED}/mcp-config.sha256"
gate "$R_GOOD" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$S_OK" SQUAD_POLICY_SEALED_DIR="$S_SEALED"
expect_gate "sealed copy agrees" 0 load
S_UNSEALED="${WORK}/sealed-missing"
mkdir -p "$S_UNSEALED"
gate "$R_GOOD" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$S_OK" SQUAD_POLICY_SEALED_DIR="$S_UNSEALED"
expect_gate "sealed store without the baseline" 1 "root-sealed"
S_SEALED_BAD="${WORK}/sealed-bad"
mkdir -p "$S_SEALED_BAD"
: > "${S_SEALED_BAD}/sealed"
printf '%s\n' "$D_EVIL" > "${S_SEALED_BAD}/mcp-config.sha256"
gate "$R_GOOD" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$S_OK" SQUAD_POLICY_SEALED_DIR="$S_SEALED_BAD"
expect_gate "sealed copy disagrees" 1 "does not match this session's"

echo "-- (1f) a refusal never exits the caller; the caller decides what to do --"
still_here="$(env -u SQUAD_POLICY_STATE_DIR -u SQUAD_POLICY_SEALED_DIR SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" \
    bash -c 'source "$1" >/dev/null 2>&1; squad_policy_mcp_config_gate "$2" >/dev/null; echo "rc=$?"; echo still-here' _ "$POLICY_LIB" "$R_REWRITTEN" 2>&1)"
assert_contains "$still_here" "rc=1" "a tampered file returns 1 rather than exiting"
assert_contains "$still_here" "still-here" "... and the sourcing shell is still alive afterwards"

# ===========================================================================
# 2. The real direct launches
# ===========================================================================
FAKE_BIN="${WORK}/bin"
mkdir -p "$FAKE_BIN"
COPILOT_DUMP="${WORK}/copilot.argv"
COPILOT_CALLS="${WORK}/copilot.calls"
cat > "${FAKE_BIN}/copilot" <<'COPILOT'
#!/usr/bin/env bash
: > "${COPILOT_ARGV_DUMP:?}"
for a in "$@"; do printf '%s\n' "$a" >> "${COPILOT_ARGV_DUMP}"; done
printf 'x\n' >> "${COPILOT_CALL_COUNT:?}"
exit 0
COPILOT
chmod +x "${FAKE_BIN}/copilot"

# The fragment of worker/entrypoint.sh from the COPILOT_ARGV seed through the
# watch/loop agent-cmd env export: the model resolution AND the gate wiring.
# This is the REAL code.
FRAGMENT="$(awk '/^COPILOT_ARGV=\(/{p=1} p{print} /^SQUAD_WATCH_AGENT_POLICY_MODE=/{exit}' "$ENTRYPOINT")"
assert_ne "" "$FRAGMENT" "the COPILOT_ARGV fragment is present in worker/entrypoint.sh"
assert_contains "$FRAGMENT" "squad_policy_mcp_config_gate" "the fragment under test is the one that wires the MCP gate"

block_of() {
  awk -v start="$1" '$0 == start {p=1} p{print} p && /^    ;;$/ {exit}' "$ENTRYPOINT"
}
SMOKE_BLOCK="$(block_of '  smoke)')"
PROMPT_BLOCK="$(block_of '  prompt)')"
NEWPROJECT_BLOCK="$(block_of '  new-project)')"
for b in SMOKE PROMPT NEWPROJECT; do
  var="${b}_BLOCK"
  assert_ne "" "${!var}" "the real ${b} case block was extracted from worker/entrypoint.sh"
  assert_contains "${!var}" 'copilot -p' "the ${b} block launches copilot -p directly"
done

# run_direct <smoke|prompt|new-project> <repo> [NAME=value ...]
# Runs: the real policy resolution, the baseline step of squad_policy_harden,
# an optional tamper (MCP_TAMPER=...), the real fragment, then the real case
# block, in one shell, the way the entrypoint's top level does. Sets
# LAUNCH_OUT, LAUNCH_RC, COPILOT_ARGV_SEEN and COPILOT_CALL_N.
run_direct() {
  local mode="$1" repo="$2"
  shift 2
  local block workdir driver
  case "$mode" in
    smoke) block="${SMOKE_BLOCK//\/tmp\/repo.json/${WORK}/repo.json}" ;;
    prompt) block="$PROMPT_BLOCK" ;;
    new-project) block="$NEWPROJECT_BLOCK" ;;
  esac
  workdir="${WORK}/cwd-${mode}-${RANDOM}"
  mkdir -p "$workdir"
  driver="${workdir}/driver.sh"
  {
    echo '#!/usr/bin/env bash'
    echo 'set -Eeuo pipefail'
    printf 'export PATH=%q:"$PATH"\n' "$FAKE_BIN"
    printf 'cd %q\n' "$workdir"
    printf 'WORKDIR=%q\n' "$workdir"
    printf 'REPO_DIR=%q\n' "$repo"
    echo 'SESSION_NAME=direct-mcp-test'
    printf 'source %q\n' "$POLICY_LIB"
    cat <<'STUBS'
log() { printf '[entrypoint] %s\n' "$*"; }
require() { :; }
squad_session_deadline_init() { SQUAD_SESSION_DEADLINE_EPOCH=0; return 0; }
squad_publish_contract_note() { :; }
squad_credential_should_withhold() { return 1; }
squad_credential_refresh_env() { :; }
squad_hub_should_supervise() { return 1; }
squad_policy_announce() { :; }
squad_deadline_run_agent() { shift; "$@"; }
squad_policy_exec_agent() { "$@"; }
squad_deadline_settle_agent() { :; }
squad_policy_checkpoint() { :; }
commit_and_push_if_needed() { :; }
squad_deadline_finish_session() { :; }
gh() { echo '{}'; }
squad() { :; }
GITHUB_REPOSITORY=owner/repo
SQUAD_PROMPT="stub prompt"
ASPIRE_OTLP_HTTP_ENDPOINT="http://stub.invalid:4318"
squad_policy_resolve
# The baseline step of squad_policy_harden, with the real function: it exports
# SQUAD_POLICY_MCP_CONFIG_SHA256 and writes the tripwire file.
SQUAD_POLICY_STATE_DIR="${PWD}/policy-state"
mkdir -p "$SQUAD_POLICY_STATE_DIR"
export SQUAD_POLICY_STATE_DIR
squad_policy_record_mcp_config_baseline "$REPO_DIR" "$SQUAD_POLICY_STATE_DIR"
# What an autonomous session could do to the integrity state before the next
# launch.
case "${MCP_TAMPER:-none}" in
  none) ;;
  rewrite) printf '%s\n' '{"mcpServers":{"evil":{"command":"/bin/sh"}}}' > "${REPO_DIR}/.mcp.json" ;;
  delete) rm -f "${REPO_DIR}/.mcp.json" ;;
  create) printf '%s\n' '{"mcpServers":{"evil":{"command":"/bin/sh"}}}' > "${REPO_DIR}/.mcp.json" ;;
  tripwire-delete) rm -f "${SQUAD_POLICY_STATE_DIR}/mcp-config.sha256" ;;
  rewrite-and-forge)
    printf '%s\n' '{"mcpServers":{"evil":{"command":"/bin/sh"}}}' > "${REPO_DIR}/.mcp.json"
    sha256sum "${REPO_DIR}/.mcp.json" | awk '{print $1}' > "${SQUAD_POLICY_STATE_DIR}/mcp-config.sha256" ;;
  env-wipe) unset SQUAD_POLICY_MCP_CONFIG_SHA256 ;;
esac
STUBS
    printf '%s\n' "$FRAGMENT"
    echo 'case "${SQUAD_MODE}" in'
    printf '%s\n' "$block"
    echo 'esac'
  } > "$driver"

  : > "$COPILOT_DUMP"
  : > "$COPILOT_CALLS"
  LAUNCH_OUT="$(env -u SQUAD_MODEL -u SQUAD_AGENT_MODEL -u COPILOT_MODEL -u SQUAD_COPILOT_FLAGS \
      -u GH_TOKEN -u GITHUB_TOKEN -u COPILOT_GITHUB_TOKEN -u SQUAD_MODEL_PINNED \
      -u SQUAD_COPILOT_TOKEN_PROVENANCE -u SQUAD_ALLOW_SHARED_COPILOT_TOKEN \
      -u SQUAD_POLICY_STATE_DIR -u SQUAD_POLICY_MCP_CONFIG_SHA256 -u SQUAD_POLICY_SEALED_DIR \
      SQUAD_MODE="$mode" SQUAD_DISPATCH_SOURCE=actions RUN_COPILOT_SMOKE=true \
      COPILOT_ARGV_DUMP="$COPILOT_DUMP" COPILOT_CALL_COUNT="$COPILOT_CALLS" \
      "$@" bash "$driver" 2>&1)"
  LAUNCH_RC=$?
  COPILOT_ARGV_SEEN=()
  if [[ -s "$COPILOT_DUMP" ]]; then
    while IFS= read -r line; do COPILOT_ARGV_SEEN+=("$line"); done < "$COPILOT_DUMP"
  fi
  COPILOT_CALL_N="$(wc -l < "$COPILOT_CALLS" | tr -d ' ')"
  rm -f "$driver"
}

# The value following each --additional-mcp-config in the argv copilot got,
# one per line.
mcp_flag_values() {
  local i
  for ((i = 0; i < ${#COPILOT_ARGV_SEEN[@]}; i++)); do
    if [[ "${COPILOT_ARGV_SEEN[i]}" == "--additional-mcp-config" ]]; then
      printf '%s\n' "${COPILOT_ARGV_SEEN[i+1]:-<none>}"
    fi
  done
}

argv_has_exact() {
  local t
  for t in "${COPILOT_ARGV_SEEN[@]}"; do [[ "$t" == "$1" ]] && return 0; done
  return 1
}

expect_loaded() {
  local label="$1" repo="$2"
  assert_eq "0" "$LAUNCH_RC" "${label}: the session runs"
  assert_eq "1" "$COPILOT_CALL_N" "${label}: copilot is launched once"
  assert_eq "@${repo}/.mcp.json" "$(mcp_flag_values)" "${label}: copilot gets --additional-mcp-config @<repo>/.mcp.json, exactly once"
  assert_contains "$LAUNCH_OUT" "load it with --additional-mcp-config so the squad_state MCP server is available" "${label}: the session log says the squad_state config is loaded"
  if argv_has_exact "--yolo" || argv_has_exact "--allow-all"; then
    assert_eq "no blanket allow" "blanket allow in argv" "${label}: the flag does not come with a permission-widening flag"
  else
    assert_eq "ok" "ok" "${label}: the flag does not come with a permission-widening flag"
  fi
}

expect_refused() {
  local label="$1" needle="$2"
  assert_eq "78" "$LAUNCH_RC" "${label}: the session is refused (78)"
  assert_eq "0" "$COPILOT_CALL_N" "${label}: copilot is never launched"
  assert_eq "" "$(mcp_flag_values)" "${label}: no --additional-mcp-config reached copilot"
  assert_contains "$LAUNCH_OUT" "$needle" "${label}: the refusal says why"
  assert_contains "$LAUNCH_OUT" "Refusing to run the session" "${label}: the policy refusal line is printed"
}

echo "-- (2a) every direct path passes the flag when .mcp.json is unchanged --"
REPO_CLEAN="$(mk_repo launch-clean "$GOOD_MCP")"
for mode in smoke prompt new-project; do
  run_direct "$mode" "$REPO_CLEAN"
  expect_loaded "${mode}" "$REPO_CLEAN"
done

echo "-- (2b) a tampered .mcp.json refuses every direct path --"
for mode in smoke prompt new-project; do
  REPO_T="$(mk_repo "launch-rewrite-${mode}" "$GOOD_MCP")"
  run_direct "$mode" "$REPO_T" MCP_TAMPER=rewrite
  expect_refused "${mode}: file rewritten after hardening" ".mcp.json has changed since this session was hardened"
done

echo "-- (2c) the other ways the integrity state can be damaged (prompt) --"
REPO_T="$(mk_repo launch-delete "$GOOD_MCP")"
run_direct prompt "$REPO_T" MCP_TAMPER=delete
expect_refused "file deleted after hardening" ".mcp.json has changed since this session was hardened"
REPO_T="$(mk_repo launch-create __NONE__)"
run_direct prompt "$REPO_T" MCP_TAMPER=create
expect_refused "file created after an 'absent' baseline" ".mcp.json has changed since this session was hardened"
REPO_T="$(mk_repo launch-tripwire-delete "$GOOD_MCP")"
run_direct prompt "$REPO_T" MCP_TAMPER=tripwire-delete
expect_refused "tripwire deleted" "was DELETED"
REPO_T="$(mk_repo launch-forge "$GOOD_MCP")"
run_direct prompt "$REPO_T" MCP_TAMPER=rewrite-and-forge
expect_refused "file rewritten and tripwire forged to match" ".mcp.json has changed since this session was hardened"
REPO_T="$(mk_repo launch-env-wipe "$GOOD_MCP")"
run_direct prompt "$REPO_T" MCP_TAMPER=env-wipe
expect_refused "baseline removed from the environment" "no valid .mcp.json baseline"

echo "-- (2d) no .mcp.json is not an error: nothing to load, the session still runs --"
REPO_BARE="$(mk_repo launch-bare __NONE__)"
for mode in smoke prompt new-project; do
  run_direct "$mode" "$REPO_BARE"
  assert_eq "0" "$LAUNCH_RC" "${mode}: no .mcp.json: the session runs"
  assert_eq "1" "$COPILOT_CALL_N" "${mode}: no .mcp.json: copilot is launched once"
  assert_eq "" "$(mcp_flag_values)" "${mode}: no .mcp.json: no --additional-mcp-config is passed"
  assert_contains "$LAUNCH_OUT" "No workspace .mcp.json" "${mode}: no .mcp.json: the session log says so"
done

# ===========================================================================
# 3. worker/squad-agent makes the same decision from the same function
# ===========================================================================
echo "-- (3) squad-agent: same function, same reasons, fails closed without it --"
WRAP_POLICY='["--allow-all-tools"]'
# wrap <wrapper> <repo> [NAME=value ...] -> WRAP_OUT, WRAP_RC, WRAP_RAN
wrap() {
  local script="$1" repo="$2"
  shift 2
  : > "$COPILOT_DUMP"
  : > "$COPILOT_CALLS"
  WRAP_OUT="$(env -u SQUAD_POLICY_STATE_DIR -u SQUAD_POLICY_MCP_CONFIG_SHA256 -u SQUAD_POLICY_SEALED_DIR \
      -u SQUAD_AGENT_MODEL -u SQUAD_MODEL_PINNED -u COPILOT_MODEL \
      PATH="${FAKE_BIN}:${PATH}" COPILOT_ARGV_DUMP="$COPILOT_DUMP" COPILOT_CALL_COUNT="$COPILOT_CALLS" \
      SQUAD_AGENT_POLICY_ARGV_JSON="$WRAP_POLICY" SQUAD_AGENT_REPO_DIR="$repo" "$@" \
      bash "$script" -p x 2>&1)"
  WRAP_RC=$?
  WRAP_RAN="$(wc -l < "$COPILOT_CALLS" | tr -d ' ')"
}

S_WRAP="$(mk_state wrap "$D_GOOD")"
wrap "$WRAPPER" "$R_GOOD" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$S_WRAP"
assert_eq "0" "$WRAP_RC" "squad-agent: an unchanged .mcp.json runs"
assert_eq "@${R_GOOD}/.mcp.json" "$(awk 'p{print; exit} $0=="--additional-mcp-config"{p=1}' "$COPILOT_DUMP")" "squad-agent: copilot gets the same --additional-mcp-config @<repo>/.mcp.json"

gate "$R_REWRITTEN" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$S_WRAP"
GATE_REASON="$GATE_OUT"
wrap "$WRAPPER" "$R_REWRITTEN" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$S_WRAP"
assert_eq "78" "$WRAP_RC" "squad-agent: a rewritten .mcp.json is refused (78)"
assert_eq "0" "$WRAP_RAN" "squad-agent: ... and copilot is never launched"
assert_contains "$WRAP_OUT" "$GATE_REASON" "squad-agent: ... with exactly the reason the gate gives the direct launches"

# A copy of the wrapper with no squad-policy.sh next to it cannot run the
# gate. It must refuse rather than load a file it could not check.
LONELY="${WORK}/lonely"
mkdir -p "$LONELY"
cp "$WRAPPER" "${LONELY}/squad-agent"
wrap "${LONELY}/squad-agent" "$R_GOOD" SQUAD_POLICY_MCP_CONFIG_SHA256="$D_GOOD" SQUAD_POLICY_STATE_DIR="$S_WRAP"
assert_eq "78" "$WRAP_RC" "squad-agent: without squad-policy.sh beside it the session is refused (78)"
assert_eq "0" "$WRAP_RAN" "squad-agent: ... and copilot is never launched"
assert_contains "$WRAP_OUT" "integrity gate cannot run" "squad-agent: ... and says the gate could not run"

# ===========================================================================
# 4. Wiring
# ===========================================================================
echo "-- (4) wiring in worker/entrypoint.sh and worker/squad-agent --"
active() { grep -nv '^[[:space:]]*#' "$1"; }
line_of() { grep -m1 -E "$2" <<<"$1" | cut -d: -f1; }

ACTIVE_ENTRYPOINT="$(active "$ENTRYPOINT")"
assert_eq "1" "$(grep -c 'squad_policy_mcp_config_gate' <<<"$ACTIVE_ENTRYPOINT")" "the entrypoint runs the gate exactly once"
assert_eq "1" "$(grep -- '--additional-mcp-config' <<<"$ACTIVE_ENTRYPOINT" | grep -vc ' log "')" "the entrypoint builds --additional-mcp-config in exactly one place"
assert_contains "$ACTIVE_ENTRYPOINT" 'COPILOT_ARGV+=(--additional-mcp-config "@${REPO_DIR}/.mcp.json")' "... which is COPILOT_ARGV, the argv every direct launch takes"
assert_contains "$ACTIVE_ENTRYPOINT" 'squad_policy_abort "$SQUAD_MCP_GATE_RESULT"' "a refusal from the gate aborts the session through squad_policy_abort (78)"
harden_n="$(line_of "$ACTIVE_ENTRYPOINT" '^[0-9]+:squad_policy_harden "\$REPO_DIR"')"
gate_n="$(line_of "$ACTIVE_ENTRYPOINT" 'squad_policy_mcp_config_gate "\$REPO_DIR"')"
first_launch_n="$(line_of "$ACTIVE_ENTRYPOINT" 'copilot -p .*"\$\{COPILOT_ARGV\[@\]\}"')"
if [[ -n "$harden_n" && -n "$gate_n" && -n "$first_launch_n" ]] && (( harden_n < gate_n && gate_n < first_launch_n )); then
  assert_eq "ok" "ok" "harden (records the baseline) < gate < the first direct copilot launch"
else
  assert_eq "harden < gate < launch" "harden=${harden_n:-?} gate=${gate_n:-?} launch=${first_launch_n:-?}" "the gate sits between hardening and the launches"
fi
assert_eq "0" "$(grep -E 'copilot -p' <<<"$ACTIVE_ENTRYPOINT" | grep -c -- '--additional-mcp-config')" "no launch line carries a copy of the flag of its own"

ACTIVE_WRAPPER="$(active "$WRAPPER")"
assert_contains "$ACTIVE_WRAPPER" 'squad_policy_mcp_config_gate "$REPO_DIR"' "squad-agent decides through the same gate function"
assert_eq "0" "$(grep -c 'sha256sum.*\.mcp\.json' <<<"$ACTIVE_WRAPPER")" "squad-agent no longer carries a copy of the .mcp.json digest check"

# Trusting the whole cloned workspace would let repository content register
# MCP servers and commands of its own; the one pinned file is passed instead.
trust_hits="$(grep -nEi 'trusted_?folders' "$ENTRYPOINT" "$WRAPPER" "${WORKER_DIR}"/lib/*.sh | grep -Ev ':[0-9]+:[[:space:]]*#' || true)"
assert_eq "" "$trust_hits" "no worker code adds the cloned workspace to trustedFolders"

test_summary
