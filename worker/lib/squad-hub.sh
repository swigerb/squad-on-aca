#!/usr/bin/env bash
# Supervise a session with Squad Hub, so a human can answer its approvals.
#
# WHY THIS EXISTS
# ---------------
# This worker runs its agent with `--allow-all-tools`, and it is right to. A
# container has no TTY and no approver, so a permission prompt would hang until
# the job's ceiling -- billing for hours to achieve nothing. Destructive
# operations are therefore made UNAVAILABLE rather than approval-gated, because
# an approval gate with no approver is a hang.
#
# Squad Hub removes the premise. It puts a human in front of an approval card
# from anywhere, including a phone. So a session supervised by a hub can afford
# to ASK.
#
# WHY THIS IS A TIGHTENING, NOT A RELAXATION
# ------------------------------------------
# The hub path drops `--allow-all-tools` and keeps everything else, deny
# patterns included. Measured against Copilot CLI 1.0.78 over ACP:
#
#   * a tool on the deny list raises NO permission request at all. It is
#     refused outright -- "denied by policy" -- so a person is never even
#     offered the chance to approve something this policy forbids. The deny
#     list resolved by agent-policy.js remains a hard floor that no human, on
#     any surface, can lift.
#   * a tool that is merely ungated DOES raise a request, carrying the literal
#     command. Those are the decisions a person now makes, and which previously
#     happened with nobody watching at all.
#
# So the set of things that run without human review SHRINKS. That is the whole
# case for the integration, and it is why the deny list is passed through
# untouched rather than being trimmed for the hub.
#
# WHAT IT REFUSES TO DO
# ---------------------
# It never falls back to the unsupervised path. An operator who configured a
# hub asked for a session a human is watching; quietly running it with blanket
# tool approval because the hub was unreachable would be the exact silent
# downgrade this repository refuses everywhere else.
#
# It also refuses a credential that is not a DEVICE token. A device token can
# be a device and nothing else -- it cannot read the hub's API, drive another
# device, or watch anyone's sessions. Shipping a personal token to a container
# instead would hand a job everything its owner can do.
#
# WATCH-ONLY (SQUAD_HUB_APPROVAL=auto)
# ------------------------------------
# Opt-in, per deployment. The session still attaches to the hub, so it is
# visible there and can be stopped from there, but nothing waits for a person:
#
#   * one-shot sessions keep `--allow-all-tools`, so Copilot raises no
#     permission request;
#   * watch/loop install every reporting hook EXCEPT `preToolUse`, the only
#     one that blocks the agent for an answer.
#
# The deny list is identical in both modes and stays a hard floor: a denied
# tool is refused outright whichever mode is set. What watch-only gives up is
# the human decision on UNGATED tools -- which is exactly what an operator who
# sets it is asking for, so it is announced in every session log, never
# implied. Any value other than `ask` (the default) or `auto` aborts.
SQUAD_HUB_APPROVAL="${SQUAD_HUB_APPROVAL:-ask}"

SQUAD_HUB_EXIT_NO_APPROVER=75
# `squad-hub oneshot` with a REQUIRED model (see squad_hub_supports_required_model)
# exits 78 when its agent did not confirm that model -- unavailable, or not
# applied -- having sent no prompt at all. Not retried, never replaced by the
# default model. (The same number squad_hub_abort uses for the worker's own
# refusals: both mean "this session must not run as asked".)
SQUAD_HUB_EXIT_MODEL_NOT_APPLIED=78
SQUAD_HUB_EXIT_REFUSED=77
SQUAD_HUB_DEVICE_TOKEN_PREFIX="sqhd1."

# The device id this job registers under.
#
# A device token may be minted with a device-id PREFIX binding, and the docs
# here tell an operator to use one (`--prefix aca-`) precisely so a credential
# shipped to a cloud job cannot claim to be someone's laptop. The hub enforces
# that binding at registration: a device id that does not start with the bound
# prefix is refused.
#
# So the id cannot be left to squad-hub's default. Its default is a hash of the
# app name -- stable, which is right for a long-lived replica, and hex, which
# can never begin with "aca-". Following the documented advice would have
# refused every session with exit 77.
#
# Per EXECUTION, not per app: two concurrent job executions are two separate
# ephemeral devices, and squad-hub is explicit that two attachments sharing one
# id fight over the same device slot.
SQUAD_HUB_DEVICE_ID_PREFIX="${SQUAD_HUB_DEVICE_ID_PREFIX:-aca-}"

# Compose the device id this execution registers under.
#
# ACA sets CONTAINER_APP_JOB_EXECUTION_NAME for a job and
# CONTAINER_APP_REPLICA_NAME for an app; the last fallback keeps this working
# in a plain container and in the test suite, where neither exists.
squad_hub_device_id() {
  local unique="${CONTAINER_APP_JOB_EXECUTION_NAME:-${CONTAINER_APP_REPLICA_NAME:-${HOSTNAME:-$$}}}"
  # Lowercased because the hub normalises the bound prefix to lower case and
  # then does a plain prefix test; a capital here would silently not match.
  printf '%s%s' "$SQUAD_HUB_DEVICE_ID_PREFIX" "$unique" | tr '[:upper:]' '[:lower:]'
}

# Cap a string before it ever leaves this container.
#
# The hub validates these fields too, but the worker owns NOT emitting an
# oversized value in the first place. Centralizing the cap keeps the helpers
# below simple and makes the tests ask one question.
squad_hub_truncate() {
  local value="${1:-}" limit="${2:-200}"
  printf '%s' "${value:0:limit}"
}

# Derive the issue number attached to this session, if any.
#
# There is no dedicated SQUAD_ISSUE_NUMBER-style env var in the worker today.
# The two untrusted dispatchers that DO attach an issue both set the same
# visible OUTPUT_BRANCH / PR_TITLE shapes instead:
#   * .github/workflows/squad-dispatch.yml -> squad/issue-<n>, "Squad: issue #<n>"
#   * worker/lib/ralph-dispatch.sh        -> squad/issue-<n>, "Squad: issue #<n>"
# Parse the branch first (the stronger signal), then fall back to the title.
# new-project uses squad/bootstrap-<session>, which must not match.
squad_hub_issue_number() {
  if [[ "${OUTPUT_BRANCH:-}" =~ ^squad/issue-([0-9]+)$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  if [[ "${PR_TITLE:-}" =~ \#([0-9]+)$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  return 1
}

# The hub shows a human-friendly device name beside the stable device id.
#
# When this session is attached to an issue, the name leads with that issue so a
# phone-sized screen still tells an approver WHICH work they are looking at.
# Without an issue, the session name is the next most specific label we have.
squad_hub_device_name() {
  local issue repo_short
  issue="$(squad_hub_issue_number || true)"
  if [[ -n "$issue" ]]; then
    repo_short="${GITHUB_REPOSITORY##*/}"
    squad_hub_truncate "#${issue} · ${repo_short}" 200
    return 0
  fi
  squad_hub_truncate "${SESSION_NAME:-squad-session}" 200
}

# Session metadata the hub can index without parsing a display name.
#
# String-only by contract: even the issue number is carried as a string, and an
# absent field is the empty string rather than null. Values are capped before the
# JSON leaves bash, so the worker's own size budget is enforced locally.
squad_hub_device_meta_json() {
  local issue repo execution_name job_name
  issue="$(squad_hub_issue_number || true)"
  repo="$(squad_hub_truncate "${GITHUB_REPOSITORY:-}" 200)"
  issue="$(squad_hub_truncate "$issue" 200)"
  execution_name="$(squad_hub_truncate "${CONTAINER_APP_JOB_EXECUTION_NAME:-}" 200)"
  job_name="$(squad_hub_truncate "${CONTAINER_APP_JOB_NAME:-}" 200)"
  SQUAD_HUB_META_REPO="$repo" \
  SQUAD_HUB_META_ISSUE="$issue" \
  SQUAD_HUB_META_EXECUTION_NAME="$execution_name" \
  SQUAD_HUB_META_JOB_NAME="$job_name" \
  node -e '
    process.stdout.write(JSON.stringify({
      repo: process.env.SQUAD_HUB_META_REPO || "",
      issue: process.env.SQUAD_HUB_META_ISSUE || "",
      executionName: process.env.SQUAD_HUB_META_EXECUTION_NAME || "",
      jobName: process.env.SQUAD_HUB_META_JOB_NAME || "",
    }));
  '
}

# Pin the id the squad-hub DAEMON registers under (issue #126).
#
# `squad_hub_run` hands the id to `squad-hub oneshot` through
# SQUAD_HUB_DEVICE_ID, which oneshot reads. The ambient path cannot: it goes
# through `squad-hub connect`, whose `--name` sets only the DISPLAY name. The
# daemon `connect` starts registers under its stable `config.deviceId`, and when
# that is unset squad-hub derives one -- sha1(hostname|user), 16 hex characters
# that can never begin with "aca-". `connect` validates the token with a probe
# whose id IS built from the token's prefix, so the probe passes and only the
# real attach is refused: "this token may not register that device id", on
# every watch cycle, for as long as the token was prefix-bound.
#
# squad-hub keeps `deviceId` across `connect` (it only patches server, token
# and name), so writing it into squad-hub's own config before connecting is
# enough. Same file squad-hub reads: SQUAD_HUB_HOME, else ~/.squad-hub.
squad_hub_seed_device_id() {
  local home="${SQUAD_HUB_HOME:-${HOME}/.squad-hub}"
  mkdir -p "$home" || return 1
  SQUAD_HUB_CONFIG_FILE="${home}/config.json" \
  SQUAD_HUB_SEED_DEVICE_ID="$(squad_hub_device_id)" \
  node -e '
    const fs = require("fs");
    const file = process.env.SQUAD_HUB_CONFIG_FILE;
    let cfg = {};
    try { cfg = JSON.parse(fs.readFileSync(file, "utf8")); } catch (e) {
      if (e.code !== "ENOENT") { console.error(`unreadable ${file}: ${e.message}`); process.exit(1); }
    }
    if (!cfg || typeof cfg !== "object" || Array.isArray(cfg)) cfg = {};
    cfg.deviceId = process.env.SQUAD_HUB_SEED_DEVICE_ID;
    fs.writeFileSync(file, JSON.stringify(cfg, null, 2));
  '
}

squad_hub_log() {
  printf '[squad-hub] %s\n' "$*"
}

squad_hub_abort() {
  squad_hub_log "$@"
  squad_hub_log "Refusing to run the session. A session configured for hub supervision must not"
  squad_hub_log "silently fall back to running unsupervised with blanket tool approval."
  exit 78
}

# Configured means BOTH halves. A URL with no token cannot attach, and a token
# with no URL has nowhere to go; either alone is a misconfiguration rather than
# an opt-out, so it is reported instead of ignored.
squad_hub_enabled() {
  if [[ -z "${SQUAD_HUB_URL:-}" && -z "${SQUAD_HUB_TOKEN:-}" ]]; then
    return 1
  fi
  if [[ -z "${SQUAD_HUB_URL:-}" ]]; then
    squad_hub_abort "SQUAD_HUB_TOKEN is set but SQUAD_HUB_URL is not, so there is no hub to attach to."
  fi
  if [[ -z "${SQUAD_HUB_TOKEN:-}" ]]; then
    squad_hub_abort "SQUAD_HUB_URL is set but SQUAD_HUB_TOKEN is not, so this device cannot attach."
  fi
  return 0
}

# Prints the numeric `exp` (epoch seconds) of a device token, or nothing. Only
# the body is decoded, inside node, and the token travels by environment, never
# argv or a log. Undecodable is not invalid: the hub is the authority, so the
# caller proceeds as before.
squad_hub_token_exp() {
  command -v node >/dev/null 2>&1 || return 0
  SQUAD_HUB_TOKEN_VALUE="${SQUAD_HUB_TOKEN:-}" node -e '
    try {
      const body = process.env.SQUAD_HUB_TOKEN_VALUE.split(".")[1];
      const exp = JSON.parse(Buffer.from(body, "base64url").toString("utf8")).exp;
      if (typeof exp === "number" && Number.isFinite(exp)) process.stdout.write(String(Math.floor(exp)));
    } catch (e) {}
  ' 2>/dev/null || true
}

# Refuse an expired device token with a clear message instead of a bare 401 at
# attach, and warn when it expires within 7 days so a long-running replica
# cannot hide an impending expiry. SQUAD_HUB_NOW_EPOCH overrides the clock.
squad_hub_check_token_expiry() {
  local exp now iso remaining
  exp="$(squad_hub_token_exp)"
  [[ "$exp" =~ ^[0-9]+$ ]] || return 0
  now="${SQUAD_HUB_NOW_EPOCH:-$(date +%s)}"
  iso="$(date -u -d "@${exp}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" || iso="epoch ${exp}"
  if (( exp <= now )); then
    squad_hub_abort \
      "hub device token expired at ${iso}." \
      "The hub refuses an expired token with HTTP 401. Mint a new one and update the squad-hub-token secret:" \
      "  squad-hub device-token --hub <url> --token <your own token> --prefix aca- --ttl-hours <n>"
  fi
  remaining=$(( exp - now ))
  if (( remaining <= 7 * 86400 )); then
    squad_hub_log "WARNING: hub device token expires at ${iso} (in $(( remaining / 3600 ))h). Rotate it before then."
    printf '::warning::hub device token expires at %s\n' "$iso"
  fi
  return 0
}

# A device token is recognisable without doing any crypto: the hub mints them
# with a distinctive prefix precisely so a caller can route on sight. Checking
# it here turns "the wrong credential was shipped to a container" into a clear
# refusal at second two, rather than a 401 buried in a log at minute forty.
squad_hub_preflight() {
  if [[ "${SQUAD_HUB_TOKEN}" != "${SQUAD_HUB_DEVICE_TOKEN_PREFIX}"* ]]; then
    squad_hub_abort \
      "SQUAD_HUB_TOKEN does not look like a device token (expected the \"${SQUAD_HUB_DEVICE_TOKEN_PREFIX}\" prefix)." \
      "A device token is minted FOR a device and can be a device and nothing else." \
      "Mint one with: squad-hub device-token --hub <url> --token <your own token> --prefix aca-"
  fi
  squad_hub_check_token_expiry
  if ! command -v squad-hub >/dev/null 2>&1; then
    squad_hub_abort "squad-hub is not installed in this image, so the session cannot be supervised."
  fi
  squad_hub_approval_mode >/dev/null
  return 0
}

# `ask` (default) or `auto` (watch-only). Anything else is a typo in a security
# setting, and guessing which one was meant is how a session ends up less
# supervised than its operator believes -- so it aborts.
squad_hub_approval_mode() {
  case "${SQUAD_HUB_APPROVAL:-ask}" in
    ask|"") printf 'ask' ;;
    auto) printf 'auto' ;;
    *)
      squad_hub_abort \
        "SQUAD_HUB_APPROVAL='${SQUAD_HUB_APPROVAL}' is not a known approval mode." \
        "Use 'ask' (a person approves ungated tools) or 'auto' (watch-only: visible in the hub, nothing waits)."
      ;;
  esac
}

# Is this the watch-only mode? Decided in THIS shell, never in a `$(...)`
# subshell, so an invalid value aborts the session instead of only the subshell.
squad_hub_auto_approve() {
  case "${SQUAD_HUB_APPROVAL:-ask}" in
    auto) return 0 ;;
    ask|"") return 1 ;;
    *) squad_hub_approval_mode >/dev/null; return 1 ;;
  esac
}

# The resolved policy, as JSON, for the hub's own argv channel.
#
# JSON because the patterns contain spaces -- `shell(git config)` -- and the
# hub's space-separated variable would tear them in half. Copilot then refuses
# to start ("Invalid rule format: shell(git"), so a mangled rule fails closed;
# it still means the session never runs, which is why the JSON channel exists.
squad_hub_policy_json() {
  local resolver="${SQUAD_POLICY_RESOLVER:-/usr/local/lib/squad-on-aca/agent-policy.js}"
  local json rc
  json="$(node "$resolver" hub-argv-json 2>&1)"; rc=$?
  if [[ "$rc" -ne 0 || -z "$json" ]]; then
    squad_hub_abort "The policy resolver produced no hub argv (exit ${rc}): ${json}"
  fi
  if [[ "$json" == *'"--allow-all-tools"'* ]]; then
    # The one thing the hub variant exists to remove. If it survived, the
    # session would attach a human to a run that never asks them anything --
    # all of the cost and none of the benefit.
    squad_hub_abort "The hub policy still contains --allow-all-tools, so no approval would ever be raised."
  fi
  if squad_hub_auto_approve; then
    # Watch-only, asked for explicitly. Restore exactly the one flag the hub
    # variant removed, in the position the direct path uses, and nothing else:
    # every deny pattern in the resolver's output is carried over untouched.
    json="$(SQUAD_HUB_POLICY_JSON="$json" node -e '
      const argv = JSON.parse(process.env.SQUAD_HUB_POLICY_JSON);
      if (!Array.isArray(argv)) process.exit(2);
      process.stdout.write(JSON.stringify(["--allow-all-tools", ...argv]));
    ')" || squad_hub_abort "Could not build the watch-only hub argv."
  fi
  printf '%s' "$json"
}

# Does this squad-hub build run a one-shot session on a REQUIRED model, strictly?
#
# The contract (squad-hub's side; asked, never guessed from a version number):
#
#   squad-hub oneshot --capabilities
#     is a bounded, side-effect-free CLI probe: it exits 0 and prints exactly one
#     JSON object, {"protocolVersion":1,"requiredModel":true}, having touched no
#     hub, device, config, daemon, agent, URL or token. It takes no other argv.
#
#   `oneshot` with SQUAD_HUB_MODEL=<id> and SQUAD_HUB_REQUIRE_MODEL=1 in its
#   environment then
#     * runs the session on exactly that model, and only after the hub's agent
#       returned that model's configuration, confirmed applied, BEFORE the first
#       prompt;
#     * otherwise sends NO prompt and exits 78 -- no warning, no default model.
#
# What counts as the answer: ONLY the probe's own stdout, parsed as JSON, with
# protocolVersion the number 1 and requiredModel the boolean true (the string
# "true" is not true). Anything else is "not supported": a build that does not
# know the flag (the pinned 0.6.0 ignores it and exits 64 for the missing hub
# URL), a non-zero exit, a timeout, more than 4096 bytes, output that is not that
# document. Not consulted, on purpose: a version number, the hub's public HTTP
# endpoint, or any log line. A required-model session is refused for it; it is
# never handed to a hub that would run it on another model and report success.
#
# The probe runs with every SQUAD_HUB_* variable removed from its environment
# and with stdin closed. It is meant to need none of them, and a build that is
# not what we think it is must not receive the device token or a URL to dial.
#
# The whole probe is bounded, children included. Its stdout goes to a private
# file, not a pipe: a pipe reader waits for EOF, and any descendant the hub left
# holding the write end (a backgrounded `sleep`, a helper it forgot) would keep
# the reader -- and the session -- waiting long after the hub itself exited. The
# hub runs in a process group of its own (`set -m`, the same idiom the Squad
# supervisor uses), under `timeout` for the deadline, and that group is sent KILL
# whenever the probe ends, however it ended: nothing a probe started outlives it.
# A probe that left anything behind is treated as not supporting the capability,
# like any other answer that is not a clean yes. The file is capped (a runaway
# writer gets SIGXFSZ) and read only after the group is gone. Only the group this
# function started is ever signalled: no name, no pattern, no other pid. A
# descendant that deliberately leaves the group (setsid) is beyond a shell's
# reach; that is the one case this does not claim to contain.
squad_hub_supports_required_model() {
  command -v squad-hub >/dev/null 2>&1 || return 1
  command -v node >/dev/null 2>&1 || return 1
  command -v timeout >/dev/null 2>&1 || return 1
  local seconds="${SQUAD_HUB_CAPABILITY_TIMEOUT_SECONDS:-10}"
  [[ "$seconds" =~ ^[0-9]+$ && "$seconds" -gt 0 ]] || seconds=10
  local -a scrub=()
  local name
  while IFS= read -r name; do
    [[ "$name" == SQUAD_HUB_* ]] && scrub+=(-u "$name")
  done < <(compgen -e)

  local answer
  answer="$(mktemp "${TMPDIR:-/tmp}/squad-hub-capabilities.XXXXXXXX" 2>/dev/null)" || return 1

  local monitor_was_on=0 probe_pid="" probe_rc=0 left_behind=0 size="" supported=1
  case "$-" in *m*) monitor_was_on=1 ;; esac
  set -m
  (
    ulimit -f 16 2>/dev/null || true
    exec env ${scrub[@]+"${scrub[@]}"} timeout -k 2 "${seconds}s" squad-hub oneshot --capabilities
  ) >"$answer" 2>/dev/null </dev/null &
  probe_pid=$!
  if [[ "$monitor_was_on" -eq 0 ]]; then set +m; fi

  wait "$probe_pid" 2>/dev/null || probe_rc=$?
  if kill -s KILL -- "-${probe_pid}" 2>/dev/null; then
    left_behind=1
    squad_hub_log "The capability probe left processes running after it ended; they were stopped, and the hub is treated as not confirming the capability."
  fi

  size="$(wc -c <"$answer" 2>/dev/null | tr -d '[:space:]')"
  if [[ "$probe_rc" -eq 0 && "$left_behind" -eq 0 && "$size" =~ ^[0-9]+$ && "$size" -le 4096 ]] \
     && timeout -k 1 "${seconds}s" node -e '
          let doc;
          try { doc = JSON.parse(require("fs").readFileSync(0, "utf8")); } catch { process.exit(1); }
          const ok = doc !== null && typeof doc === "object" && !Array.isArray(doc)
            && doc.protocolVersion === 1 && doc.requiredModel === true;
          process.exit(ok ? 0 : 1);
        ' <"$answer" >/dev/null 2>&1; then
    supported=0
  fi
  rm -f "$answer"
  return "$supported"
}

# Run ONE supervised session and return its exit code.
#
# `squad-hub oneshot` is the hub's documented entry point for a job platform.
# Everything travels by environment because that is what a job platform can
# set, and the exit codes are the contract.
# Issue #154: milliseconds for SQUAD_HUB_MAX_SESSION_MS -- the time left until
# SQUAD_SESSION_DEADLINE_EPOCH plus the watchdog's SIGINT and SIGTERM graces
# plus SQUAD_HUB_CEILING_MARGIN_SECONDS. Prints nothing without a usable
# deadline, so the hub keeps whatever the operator configured.
SQUAD_HUB_CEILING_MARGIN_SECONDS=120
squad_hub_session_ceiling_ms() {
  local deadline="${SQUAD_SESSION_DEADLINE_EPOCH:-}" int_grace="${SQUAD_DEADLINE_INT_GRACE_SECONDS:-60}" term_grace="${SQUAD_DEADLINE_TERM_GRACE_SECONDS:-30}" left
  [[ "$deadline" =~ ^[0-9]+$ ]] || return 0
  [[ "$int_grace" =~ ^[0-9]+$ ]] || int_grace=60
  [[ "$term_grace" =~ ^[0-9]+$ ]] || term_grace=30
  left=$(( deadline - EPOCHSECONDS ))
  (( left < 0 )) && left=0
  printf '%s' $(( (left + int_grace + term_grace + SQUAD_HUB_CEILING_MARGIN_SECONDS) * 1000 ))
}

squad_hub_run() {
  local prompt="$1"
  local policy_json device_name device_meta_json

  # A session that was required to run on a specific model (SQUAD_MODEL, set by
  # the entrypoint's model resolution) is only supervised by a hub that can
  # guarantee it. `copilot --acp` silently ignores a --model argv flag, and a
  # hub that treats the model as a preference falls back to its default with
  # only a warning (squad-hub 0.6.0, acp-session.js) -- the session would run on
  # a model nobody chose and report success, the silent fallback the model pin
  # exists to rule out. So the hub is asked, once, with a bounded probe whether
  # it has the strict required-model capability (squad_hub_supports_required_model);
  # a build that does not say so is refused, loudly, instead of being run on its
  # default. The supervision itself is untouched: the same approvals, device
  # identity and lease apply; only the model becomes mandatory.
  # (watch/loop under the hub are unaffected: their agent is worker/squad-agent,
  # which runs `copilot --model <pin>` directly.)
  local required_model="${SQUAD_MODEL:-}"
  if [[ -z "$required_model" && "${SQUAD_MODEL_PINNED:-0}" == 1 ]]; then
    squad_hub_abort \
      "SQUAD_MODEL_PINNED=1 but SQUAD_MODEL is empty, so the model this session requires is unknown." \
      "Refusing to hand it to the hub, which would choose a model itself."
  fi
  if [[ -n "$required_model" ]]; then
    if [[ "$required_model" == -* || "$required_model" == *[[:space:]]* || "$required_model" == *[[:cntrl:]]* ]]; then
      squad_hub_abort "SQUAD_MODEL '${required_model}' is not a usable model id; refusing to pass it to the hub."
    fi
    if [[ -n "${SQUAD_HUB_MODEL:-}" && "${SQUAD_HUB_MODEL,,}" != "${required_model,,}" ]]; then
      squad_hub_abort \
        "SQUAD_HUB_MODEL='${SQUAD_HUB_MODEL}' disagrees with the model this session is pinned to ('${required_model}')." \
        "Two models were asked for; refusing to choose one. Make them the same, or remove SQUAD_HUB_MODEL."
    fi
    if ! squad_hub_supports_required_model; then
      squad_hub_abort \
        "This session is pinned to model '${required_model}', and the installed squad-hub did not confirm it can enforce that: 'squad-hub oneshot --capabilities' must print {\"protocolVersion\":1,\"requiredModel\":true} and exit 0." \
        "Without that the hub could run the session on its default model if the pinned one is unavailable, with no error." \
        "Install a squad-hub build that implements the probe (squad-hub@0.7.0 or later). The hub's own configuration is not at fault and is left as it is."
    fi
    squad_hub_log "Required model: ${required_model} (hub build confirmed it can fail closed on it; no fallback)."
  fi
  policy_json="$(squad_hub_policy_json)"
  device_name="${SQUAD_HUB_DEVICE_NAME:-$(squad_hub_device_name)}"
  device_name="$(squad_hub_truncate "$device_name" 200)"
  device_meta_json="$(squad_hub_device_meta_json)"

  squad_hub_log "Supervising this session with the hub at ${SQUAD_HUB_URL}."
  squad_hub_log "Registering as device $(squad_hub_device_id)."
  squad_hub_log "Reporting this session as \"${device_name}\"."
  if squad_hub_auto_approve; then
    squad_hub_log "Approval mode: auto (watch-only, SQUAD_HUB_APPROVAL=auto)."
    squad_hub_log "  The session is visible in the hub and can be stopped there; nothing waits for a person."
    squad_hub_log "  Tool policy: --allow-all-tools kept, deny list intact. A denied tool is still refused outright."
  else
    squad_hub_log "Tool policy: --allow-all-tools dropped, deny list intact."
    squad_hub_log "  A denied tool is still refused outright and is never offered to a human."
    squad_hub_log "  Anything else now asks, and waits for a person to answer."
  fi

  local rc=0
  # A required model travels as SQUAD_HUB_MODEL=<id> with SQUAD_HUB_REQUIRE_MODEL=1,
  # set for this one command only (`env` prefix; this shell's environment is not
  # changed). Together they mean "this model, confirmed by the agent before the
  # first prompt, or nothing runs" -- exit 78. A session that is NOT pinned gets
  # neither from this function: the repository is not choosing a model for it,
  # and whatever Hub configuration the operator set is passed through as it is.
  local -a hub_oneshot=(squad-hub oneshot)
  if [[ -n "$required_model" ]]; then
    hub_oneshot=(env "SQUAD_HUB_MODEL=${required_model}" SQUAD_HUB_REQUIRE_MODEL=1 squad-hub oneshot)
  fi
  # Issue #154: the hub stops a one-shot session at SQUAD_HUB_MAX_SESSION_MS
  # (three hours by default). If that falls before this worker's deadline, the
  # hub ends the agent first and the session fails instead of publishing.
  # Set it, for this one command, past the deadline and the watchdog's graces.
  local ceiling_ms
  local -a hub_ceiling_env=()
  ceiling_ms="$(squad_hub_session_ceiling_ms)"
  if [[ -n "$ceiling_ms" ]]; then
    hub_ceiling_env=(env "SQUAD_HUB_MAX_SESSION_MS=${ceiling_ms}")
    squad_hub_log "Hub session ceiling: $((ceiling_ms / 1000))s, after this session's deadline so the deadline watchdog always acts first."
  fi

  # Same telemetry wiring as the unsupervised `copilot -p` path in entrypoint.sh.
  # squad-hub spawns `copilot --acp` with its own environment, so without these
  # the global default (COPILOT_OTEL_ENABLED=false, gRPC endpoint) wins and a
  # supervised session never reaches Aspire.
  OTEL_EXPORTER_OTLP_ENDPOINT="${ASPIRE_OTLP_HTTP_ENDPOINT:-$OTEL_EXPORTER_OTLP_ENDPOINT}" \
  COPILOT_OTEL_ENABLED=true \
  COPILOT_OTEL_EXPORTER_TYPE=otlp-http \
  SQUAD_HUB_ONESHOT=1 \
  SQUAD_HUB_PROMPT="$prompt" \
  SQUAD_HUB_CWD="$REPO_DIR" \
  SQUAD_HUB_DEVICE_ID="$(squad_hub_device_id)" \
  SQUAD_HUB_DEVICE_NAME="$device_name" \
  SQUAD_HUB_DEVICE_META_JSON="$device_meta_json" \
  SQUAD_HUB_AGENT_EXTRA_ARGS_JSON="$policy_json" \
    ${hub_ceiling_env[@]+"${hub_ceiling_env[@]}"} "${hub_oneshot[@]}" || rc=$?

  case "$rc" in
    0)
      squad_hub_log "Supervised session completed."
      ;;
    "$SQUAD_HUB_EXIT_NO_APPROVER")
      squad_hub_log "The session asked for permission and no hub was connected, so nobody could answer."
      squad_hub_log "It was stopped rather than billed to the job timeout."
      squad_hub_log "Either make the hub reachable, or dispatch this run unattended."
      ;;
    "$SQUAD_HUB_EXIT_MODEL_NOT_APPLIED")
      squad_hub_log "The hub did not confirm the required model '${required_model:-<none>}' (unavailable, or not applied); no prompt was sent."
      squad_hub_log "No retry, no fallback model: the session stops here."
      ;;
    "$SQUAD_HUB_EXIT_REFUSED")
      squad_hub_log "The hub refused this device. Retrying a policy refusal never succeeds."
      squad_hub_log "Check that the device token is current and that its prefix matches this job."
      squad_hub_log "This job registers as \"$(squad_hub_device_id)\", so a token minted with"
      squad_hub_log "--prefix must use a prefix that id starts with (default \"aca-\")."
      ;;
    *)
      squad_hub_log "Supervised session failed (exit ${rc})."
      ;;
  esac
  return "$rc"
}

# Report the pull request this session opened, if this image knows how.
#
# The default image pins Squad Hub v0.7.4. Custom builds can still use an older
# hub, so detect the new verb rather than assuming every image has it.
#
# Deliberately NOT squad_hub_enabled: that function `squad_hub_abort`s (exit 78)
# on a half-configuration, which is correct for the SUPERVISION gate -- a
# session that was asked to run supervised must never quietly run unsupervised
# instead. This call site is different. `shell` mode calls
# commit_and_push_if_needed with no earlier hub check at all (it never calls
# squad_hub_should_supervise/squad_hub_preflight), so a half-configured hub
# would otherwise be discovered for the FIRST time here -- after the branch is
# already pushed and the pull request already open -- and would abort a
# successful session over a reporting step the brief says must "never fail the
# session". So the check here is read-only: both halves present, or skip.
#
# No --session: the hub's session id is generated by the daemon, never the
# worker's SESSION_NAME, and report-pr defaults to this device's most recent
# session, which is the oneshot session. The device id must match the oneshot
# run's (aca-<execution>), or the hub treats it as another device and refuses.
squad_hub_report_pr() {
  local url="$1" number="$2" title="${3:-}"
  if [[ -z "${SQUAD_HUB_URL:-}" || -z "${SQUAD_HUB_TOKEN:-}" ]]; then
    if [[ -n "${SQUAD_HUB_URL:-}" || -n "${SQUAD_HUB_TOKEN:-}" ]]; then
      squad_hub_log "Hub half-configured (one of SQUAD_HUB_URL/SQUAD_HUB_TOKEN is unset); skipping PR reporting rather than failing an already-published session over it."
    fi
    return 0
  fi
  if [[ -z "$url" || -z "$number" ]]; then
    squad_hub_log "No pull request to report to the hub."
    return 0
  fi
  local help_text=""
  if command -v squad-hub >/dev/null 2>&1; then
    help_text="$(squad-hub --help 2>&1 || true)"
  fi
  if [[ "$help_text" != *report-pr* ]]; then
    squad_hub_log "This image's squad-hub has no 'report-pr' verb yet (needs squad-hub >= 0.7.0); skipping PR reporting to the hub."
    return 0
  fi

  local args=(report-pr --url "$url" --number "$number")
  [[ -n "$title" ]] && args+=(--title "$(squad_hub_truncate "$title" 200)")

  # Bounded so an unreachable hub cannot eat the #134 publish margin.
  local runner=()
  command -v timeout >/dev/null 2>&1 && runner=(timeout 20s)

  if SQUAD_HUB_DEVICE_ID="$(squad_hub_device_id)" \
     SQUAD_HUB_DEVICE_NAME="$(squad_hub_truncate "${SQUAD_HUB_DEVICE_NAME:-$(squad_hub_device_name)}" 200)" \
     SQUAD_HUB_DEVICE_META_JSON="$(squad_hub_device_meta_json)" \
     ${runner[@]+"${runner[@]}"} squad-hub "${args[@]}" >/dev/null 2>&1; then
    squad_hub_log "Reported pull request #${number} to the hub."
  else
    squad_hub_log "Could not report pull request #${number} to the hub (non-fatal; the PR is already open)."
  fi
  return 0
}

# --- ambient supervision, for the modes that own their own loop ---------------
#
# `squad_hub_run` above supervises ONE session, which is what `prompt` and
# `new-project` need. `watch`, `loop` and `ralph` are different: the `squad` CLI
# owns the loop and spawns Copilot itself, many times, so there is no single
# session to wrap and no seam to wrap it at.
#
# That gap is why a hub could be configured, valid and reachable and still show
# nothing at all for the modes doing the actual work.
#
# The seam that does exist is Copilot's own hooks. They are user-level, so they
# fire for EVERY Copilot session on the machine, whoever spawned it -- verified
# against Copilot CLI 1.0.79 by spawning a session from an unrelated parent
# process and watching it register itself. So instead of wrapping the loop, the
# container attaches once as a device and lets each session the loop starts
# report itself.
#
# Requires squad-hub >= 0.4.1, which is where `hooks` arrived.

# Is ambient supervision actually available in this image?
#
# Asked rather than assumed, because the image can legitimately be built with
# SQUAD_HUB_SPEC=none, or pinned to a version that predates `hooks`. A missing
# verb must read as "this image cannot do it" rather than as a crash.
squad_hub_has_hooks() {
  command -v squad-hub >/dev/null 2>&1 \
    && squad-hub --help 2>&1 | grep -q 'squad-hub hooks'
}

# Attach this container to the hub, and make every Copilot session it starts
# report itself.
#
# Fails loudly. A mode that was told to supervise and then quietly did not is
# the whole defect this exists to close: the operator sets a URL and a token,
# sees no error, and reasonably concludes the work is supervised.
squad_hub_supervise_ambient() {
  squad_hub_preflight

  if ! squad_hub_has_hooks; then
    squad_hub_abort \
      "This image's squad-hub has no 'hooks' verb, so ${SQUAD_MODE:-this mode} cannot be supervised." \
      "Ambient supervision needs squad-hub >= 0.4.1." \
      "Rebuild with --build-arg SQUAD_HUB_SPEC=squad-hub@0.4.1 (or later), or unset SQUAD_HUB_URL/SQUAD_HUB_TOKEN to run unattended on purpose."
  fi

  squad_hub_log "Supervising this container with the hub at ${SQUAD_HUB_URL}."
  squad_hub_log "Attaching as device $(squad_hub_device_id)."

  if ! squad_hub_seed_device_id; then
    squad_hub_abort \
      "Could not set the squad-hub device id to $(squad_hub_device_id)." \
      "Without it the daemon registers under a hex id that an aca- bound token refuses."
  fi

  # `connect`, not `start`. Two reasons, both found by reading the CLI rather
  # than assuming:
  #
  #   * `start` accepts no --name, so the device would appear under the
  #     container's hostname -- a random ACA replica id nobody can identify.
  #   * `start` returns 0 even when the hub REFUSES the attach; it prints
  #     "(NOT connected)" and exits successfully. An abort keyed on its exit
  #     code would therefore never fire, and the mode would run unsupervised
  #     while reporting that it was supervised -- the exact defect this
  #     replaces, reintroduced one layer down.
  #
  # `connect` validates the token, attaches, and returns non-zero when the hub
  # refuses. It starts the daemon itself.
  if ! squad-hub connect \
        --hub "$SQUAD_HUB_URL" \
        --token "$SQUAD_HUB_TOKEN" \
        --name "$(squad_hub_device_id)"; then
    squad_hub_abort \
      "Could not attach to the hub at ${SQUAD_HUB_URL} as $(squad_hub_device_id)." \
      "A device that cannot attach cannot be supervised, and this mode was asked to be." \
      "Check the device token is current, and that its --prefix matches this device id."
  fi

  # Installed AFTER the daemon is up, so the first session cannot fire a hook
  # into nothing. squad-hub 0.4.1+ leaves an unsupervised session alone when the
  # daemon is unreachable, so this does not degrade unrelated work in the image.
  if ! squad-hub hooks install --force; then
    squad_hub_abort "Could not install the Copilot hooks, so sessions this mode starts would not be visible."
  fi

  if squad_hub_auto_approve; then
    if ! squad_hub_hooks_observe_only; then
      squad_hub_abort \
        "Could not make the installed hooks watch-only, so sessions would still wait for approval." \
        "Use SQUAD_HUB_APPROVAL=ask, or check the squad-hub hook file format for this image's squad-hub."
    fi
    squad_hub_log "Approval mode: auto (watch-only, SQUAD_HUB_APPROVAL=auto)."
    squad_hub_log "Every Copilot session started here will register itself and report what it is doing."
    squad_hub_log "Nothing waits for a person; the deny list still refuses forbidden tools outright."
    return 0
  fi

  squad_hub_log "Every Copilot session started here will register itself, report what it is doing,"
  squad_hub_log "and ask before it acts. An approval nobody answers is refused, never granted."
  return 0
}

# Watch-only for the ambient path: drop the ONE hook that blocks for an answer.
#
# Watch/loop agents run with `--allow-all-tools`; squad-hub's `preToolUse` hook
# is what turns each tool call into an approval card (its "ask" overrides
# allow-all). Every other hook only REPORTS -- registration, prompts, tool
# results, turn ends -- and is what keeps the session visible. Removing exactly
# `preToolUse` therefore keeps the visibility and removes the wait.
#
# Edits squad-hub's own file in Copilot's hooks dir (COPILOT_HOME, else
# ~/.copilot, the same resolution squad-hub uses), and refuses any shape it does
# not recognise rather than guessing: an unexpected format must not leave a
# session believed watch-only that still blocks, or the reverse.
squad_hub_hooks_observe_only() {
  local file="${COPILOT_HOME:-${HOME}/.copilot}/hooks/squad-hub.json"
  SQUAD_HUB_HOOK_FILE="$file" node -e '
    const fs = require("fs");
    const file = process.env.SQUAD_HUB_HOOK_FILE;
    let cfg;
    try { cfg = JSON.parse(fs.readFileSync(file, "utf8")); } catch (e) {
      console.error(`cannot read ${file}: ${e.message}`); process.exit(1);
    }
    const hooks = cfg && cfg.hooks;
    if (!cfg || cfg.version !== 1 || !hooks || typeof hooks !== "object" || !hooks.sessionStart) {
      console.error(`${file} is not a squad-hub v1 hook file`); process.exit(1);
    }
    delete hooks.preToolUse;
    fs.writeFileSync(file, JSON.stringify(cfg, null, 2));
    const check = JSON.parse(fs.readFileSync(file, "utf8"));
    if (check.hooks.preToolUse || !check.hooks.sessionStart) process.exit(1);
  '
}

# Detach, on the way out.
#
# Best effort by design: the work is already finished by the time this runs, and
# a failure to tidy up must not turn a successful session into a failed one.
squad_hub_release_ambient() {
  command -v squad-hub >/dev/null 2>&1 || return 0
  squad-hub hooks remove >/dev/null 2>&1 || true
  squad-hub stop >/dev/null 2>&1 || true
  return 0
}
