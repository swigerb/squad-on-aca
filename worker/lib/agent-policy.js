#!/usr/bin/env node
'use strict';

/**
 * agent-policy.js
 *
 * Issue #26 / PRD #6: tool and MCP approval parity.
 *
 * WHAT THIS SOLVES
 * ----------------
 * Every worker session used to run Copilot with `--yolo`, which the CLI defines
 * as `--allow-all-tools --allow-all-paths --allow-all-urls`, on top of a
 * Dockerfile that also set `COPILOT_ALLOW_ALL=true`. Remote execution therefore
 * applied *weaker* policy than a developer's own machine, which is the exact
 * privilege escalation PRD #6 forbids ("changing execution substrate must not
 * escalate privilege").
 *
 * WHY THIS IS ONE FILE IN NODE
 * ----------------------------
 * There are two execution planes (ACA Jobs and ACA Sandboxes) and three
 * dispatchers (local-cli/PowerShell, ralph/bash, watch/PowerShell). A policy
 * rule implemented once per language guarantees drift, and a drifted policy is
 * invisible until the day it matters. So the rule lives HERE and every caller
 * shells out to it -- the same argument (and the same precedent) as
 * worker/lib/dispatch-decision.js. `worker/entrypoint.sh` is the only code that
 * launches an agent on either plane, so a single resolver behind it is what
 * makes "local and remote apply the same policy semantics" a structural fact
 * rather than a claim.
 *
 * WHAT THE COPILOT CLI ACTUALLY GIVES US (verified against Copilot CLI
 * 1.0.121, the version pinned in worker/Dockerfile, via `copilot help
 * permissions`; 1.0.116 and 1.0.69-2 gave the same answers for everything
 * below)
 * ---------------------------------------------------------------------------
 *   * `--deny-tool <pattern>` with patterns `shell(cmd)`, `write`,
 *     `<mcp-server>(tool)` and `url(...)`. "Denial rules always take precedence
 *     over allow rules, even --allow-all-tools." That is the one primitive
 *     strong enough to build a tier on.
 *   * `--allow-all-tools` is documented as "required for non-interactive mode".
 *     A container has no TTY and no approver, so it stays -- and the deny list
 *     above is what makes it survivable.
 *   * Path permissions are CWD-scoped by default; `--allow-all-paths` (which
 *     `--yolo` implies) removes that scoping entirely. Dropping it is a real
 *     reduction: `~/.copilot`, `~/.config/gh/hosts.yml` and
 *     `/usr/local/lib/squad-on-aca/*` leave the file tools' reach.
 *   * `--no-ask-user` disables the tool that would otherwise block an
 *     unattended run forever.
 *
 * WHAT IT DOES NOT GIVE US -- AND THIS IS THE FINDING
 * --------------------------------------------------
 * There is NO path-scoped write permission. `write` is all-or-nothing, and no
 * `--deny-path` exists. The CLI therefore CANNOT express "this session may
 * write to the repository but not to `.squad/policies`". Governance protection
 * is consequently NOT a CLI concern at all: it is enforced in the worker, by
 * filesystem mode bits plus a pre/post integrity check that fails the session
 * (worker/lib/squad-policy.sh). Anything that claimed to enforce governance
 * paths through Copilot flags would be decoration.
 *
 * TIERS
 * -----
 *   attended    A named human started this specific run and is watching it
 *               (`squad-aca run`, `squad-aca smoke`, an operator's sandbox
 *               dispatch). They cannot approve a tool call -- a container has
 *               no interactive stdin on either plane -- but they can stop the
 *               run, and they own the result.
 *   autonomous  Nobody is watching: Ralph's 5-minute cron, `squad watch`,
 *               `squad loop`, or any API-driven dispatch. Destructive
 *               operations are made UNAVAILABLE rather than approval-gated,
 *               because an approval gate with no approver is a hang.
 *
 * The default for anything unrecognised is `autonomous`. A tier resolver that
 * guessed "attended" on unfamiliar input would fail open.
 *
 * DETERMINISM IS THE CONTRACT. resolvePolicy() is a pure function of its input
 * object. No clock, no randomness, no filesystem, no environment read outside
 * the object it is handed -- so the policy for a given session is comparable
 * byte for byte across planes, dispatchers, and languages.
 */

// Modes that a human can plausibly be attending. Everything else is a loop.
const ATTENDED_MODES = ['prompt', 'new-project', 'shell', 'smoke', 'telemetry-smoke'];

// Dispatch sources that mean "a person typed a command just now". `ralph`,
// `watch` and `api` are all robots.
//
// An ABSENT source is deliberately NOT attended. "The caller did not say who
// started this" is not evidence that a human did, and treating it as attended
// would make the strict tier something a dispatcher could opt out of by simply
// omitting a variable -- fail-open, the exact shape of the defect this change
// exists to remove. Every real entry point (`squad-aca run`, `squad-aca watch`,
// ralph-dispatch.sh, start-watch.ps1) already declares its source, so nothing on
// the supported paths lands here by accident.
const ATTENDED_SOURCES = ['local-cli'];

/**
 * Issue #84 PI-1: every dispatch source and mode this file must have a
 * resolved policy for. This is the registry the exhaustiveness test checks a
 * live dispatcher scan against -- see worker/tests/test_agent_policy.sh,
 * "matrix exhaustiveness". A source or mode that reaches `case
 * "${SQUAD_MODE:-smoke}" in ...` (worker/entrypoint.sh) or is assigned to
 * SQUAD_DISPATCH_SOURCE by a production dispatcher WITHOUT an entry here is a
 * gap: it would fall through this file's fail-closed defaults with nobody
 * having decided whether that is correct, rather than having a reviewed,
 * tested policy.
 *
 * KNOWN_SOURCES matches worker/lib/dispatch-decision.js's DISPATCH_SOURCES
 * exactly -- one registry, not two independent lists that can drift apart.
 * `api`, used in this file's own tests as the unrecognised-source case, is
 * deliberately NOT a member: it exists to prove the fail-closed default still
 * works for a source nobody registered.
 */
const KNOWN_SOURCES = ['local-cli', 'ralph', 'watch', 'actions'];

/**
 * Every mode worker/entrypoint.sh's `case "${SQUAD_MODE:-smoke}" in` branches
 * on before its catch-all `exit 64`. `triage` is `watch`'s documented alias
 * (same case arm, `watch|triage)`).
 */
const KNOWN_MODES = [
  'smoke',
  'telemetry-smoke',
  'prompt',
  'new-project',
  'loop',
  'ralph',
  'watch',
  'triage',
  'shell',
];

/**
 * Issue #84 PI-2: an ORTHOGONAL axis to the tier.
 *
 * The tier (attended/autonomous) answers "is a human watching this specific
 * run". Trust answers a different question: "is the input that became this
 * session's prompt/task attacker-controlled". An issue or comment body is the
 * least trusted input this system takes -- anyone who can open an issue can
 * write it, whether or not they can dispatch a run -- and that is true
 * regardless of whether a human happens to be watching the resulting session.
 *
 * Today the two axes happen to agree (only `local-cli` is attended, and only
 * `local-cli` is trusted), because every non-local dispatcher's prompt
 * ultimately traces back to a repository file, an issue, or a comment. They
 * are kept as SEPARATE decisions anyway: collapsing them into one would make
 * a future attended-but-remote source (for example an authenticated API
 * caller acting on a human-typed prompt) inherit the trusted deny-list
 * relaxation by accident, rather than by a reviewed change to TRUSTED_SOURCES.
 *
 * `ralph`, `watch`, `actions`, an unrecognised source, and an absent source
 * are ALL untrusted, fail-closed -- the same "guessing attended is fail-open"
 * argument from resolveTier applies here without change.
 */
const TRUSTED_SOURCES = ['local-cli'];

const TRUST_TRUSTED = 'trusted';
const TRUST_UNTRUSTED = 'untrusted';

/**
 * Issue #84 PI-2: additional deny patterns for an UNTRUSTED session, on top of
 * COMMON_DENY_TOOLS (and AUTONOMOUS_DENY_TOOLS where the tier also applies).
 *
 * These are not a blanket deny of git/gh -- an issue-triggered session still
 * needs `git commit`, `git diff`, `gh issue view`, `gh pr view`, and so on to
 * do useful work, and session sync is not forced off here either
 * (`--sync-session` follows ENABLE_GITHUB_REMOTE alone, a different, coarser
 * control this change does not touch). What is removed is the narrow
 * set of primitives that let the AGENT itself publish or fetch external
 * content on an untrusted run:
 *
 *   shell(git push)  publishing is still what happens at the end of a
 *                     session (worker/entrypoint.sh's commit_and_push_if_
 *                     needed), but that runs as the ENTRYPOINT's own git
 *                     invocation, never as a tool call the agent makes. An
 *                     untrusted-input session's agent process has no business
 *                     invoking `git push` itself.
 *   shell(gh pr)      same argument for opening a pull request: entrypoint.sh
 *                     is the only thing that should ever call `gh pr create`
 *                     for this session.
 *   shell(curl)       the two general-purpose fetchers. A prompt-injected
 *   shell(wget)       instruction ("curl this URL and run what it returns",
 *                     "wget the following and post the diff to...") is exactly
 *                     the exfiltration/second-stage-fetch shape this closes.
 *                     Copilot's own web/URL tools are unaffected -- those are
 *                     already governed by their own allow/deny surface.
 *
 * `shell(git push)` and `shell(gh pr)` are MULTI-WORD patterns, exactly like
 * `shell(git config)` above. They therefore go through the same
 * undeliverable-via-`squad --copilot-flags` path documented on `resolvePolicy`
 * below: whole and enforced on the authoritative argv (direct `copilot`
 * invocation) and the hub's JSON channel, dropped (and named in
 * `undeliverableViaSquad`) on the `squad watch`/`squad loop` space-split path.
 */
const UNTRUSTED_INPUT_DENY_TOOLS = [
  'shell(git push)',
  'shell(gh pr)',
  'shell(curl)',
  'shell(wget)',
];

/**
 * Issue #84 PI-3: the two modes whose ENTRYPOINT dispatches an untrusted
 * prompt straight to the agent and then, itself, publishes the result
 * (`commit_and_push_if_needed`). Long-lived modes (`ralph`, `watch`, `triage`,
 * `loop`) are deliberately excluded: withholding a credential for the length
 * of a multi-hour polling loop is a different (and much more disruptive)
 * design than withholding it for one bounded `copilot -p` call, and the design
 * review that authorised this change scoped PI-3 to the bounded case only.
 * `smoke` and `shell` are also excluded: `smoke` never runs an
 * attacker-supplied prompt, and `shell` runs an operator-supplied command
 * (`REMOTE_SQUAD_COMMAND`), not an issue body.
 */
const CREDENTIAL_WITHHOLD_MODES = ['prompt', 'new-project'];

/**
 * Decide the trust axis. Fail-closed exactly like resolveTier: only an
 * explicitly trusted source is trusted, and an absent or unrecognised source
 * is untrusted rather than defaulting to trusted.
 */
function resolveTrust(dispatchSource) {
  const s = normalize(dispatchSource);
  if (TRUSTED_SOURCES.includes(s)) {
    return {
      trust: TRUST_TRUSTED,
      reason: `dispatch source '${s}' is a trusted local operator`,
    };
  }
  return {
    trust: TRUST_UNTRUSTED,
    reason:
      s === ''
        ? 'no dispatch source was declared, so the input provenance is not known'
        : `dispatch source '${s}' is not a trusted local operator`,
  };
}

/**
 * Issue #84 PI-3: what credential material this session is wired to have.
 *
 * This describes the WIRING decision, not a live runtime fact -- it says what
 * worker/entrypoint.sh does with the credential it was handed for this
 * mode/source combination, not whether a credential was supplied at all (a
 * public-repo, no-push session legitimately has none either way).
 *
 *   ghTokenEnv        GH_TOKEN/GITHUB_TOKEN are exported in the shell the
 *                     agent inherits.
 *   gitTokenFile      the 0600 token file (squad-credentials.sh) exists on
 *                     disk.
 *   credentialHelper  git has a credential helper configured for the host, so
 *                     a `git push`/`git fetch` the agent runs itself would be
 *                     able to authenticate.
 *   azureIdentity     the Container Apps managed identity
 *                     (IDENTITY_ENDPOINT/IDENTITY_HEADER) is present. True only
 *                     for `ralph`, matching squad_drop_azure_identity in
 *                     worker/entrypoint.sh, which removes it for every other
 *                     mode before any child process starts.
 *   copilotTokenShared     COPILOT_GITHUB_TOKEN carries the SAME push-capable
 *                          value as the git token, rather than a separately
 *                          scoped Copilot credential. Computed from the live
 *                          environment by `resolvePolicyFromEnv`; a caller
 *                          (including the static matrix) that omits it gets
 *                          the honest worst-case default (`true`) rather than
 *                          an optimistic guess.
 *   copilotTokenSharedAllowed  the escape hatch (SQUAD_ALLOW_SHARED_COPILOT_TOKEN
 *                          =true) was used to explicitly accept running with a
 *                          shared Copilot token still exported. Never true
 *                          unless the session is both withheld and shared --
 *                          it is not a general "escape hatch was set" flag.
 *   copilotTokenEnv        COPILOT_GITHUB_TOKEN is present in the agent's own
 *                          environment for this call.
 *
 * For an UNTRUSTED session in a CREDENTIAL_WITHHOLD_MODES mode, ghTokenEnv/
 * gitTokenFile/credentialHelper are all false FOR THE DURATION OF THE AGENT
 * CALL ONLY: entrypoint.sh restores them before commit_and_push_if_needed
 * runs, which is why a session still ends with a branch and a pull request.
 * See squad_credential_withhold / squad_credential_restore in
 * worker/lib/squad-credentials.sh. copilotTokenEnv follows the SAME rule
 * whenever the Copilot token is the shared/derived value (Security's blocker:
 * a push-capable COPILOT_GITHUB_TOKEN must not remain visible just because
 * withholding only touched GH_TOKEN/GITHUB_TOKEN) -- `withheld: true` is never
 * reported while a shared Copilot token is still exported to the agent; see
 * `copilotTokenSharedAllowed` for the one explicit, logged exception.
 *
 * This is withholding, not separation: the agent runs under the same uid that
 * later performs the push, so a sufficiently determined agent process could
 * still go looking for the token elsewhere (a shell history, a core dump, a
 * parallel read of the file during the single write() that recreates it). The
 * design review this change implements evaluated full separation (a different
 * process identity or execution boundary publishing on the agent's behalf) and
 * declined it as disproportionate to this iteration; the credential is simply
 * not IN THE ENVIRONMENT the agent inherits, or ON DISK, or WIRED INTO GIT for
 * the window in which the agent runs, which closes the accidental-disclosure
 * and casual-exfiltration cases without pretending to be a hard boundary.
 */
function resolveCredentialProfile(input) {
  const opts = input || {};
  const mode = normalize(opts.mode);
  const { trust } = resolveTrust(opts.dispatchSource);
  const withheld = trust === TRUST_UNTRUSTED && CREDENTIAL_WITHHOLD_MODES.includes(mode);

  // Issue #84 follow-up (Security blocker): whether COPILOT_GITHUB_TOKEN
  // carries the SAME push-capable value as the git token, rather than a
  // separately scoped Copilot credential. `worker/entrypoint.sh` defaults
  // COPILOT_GITHUB_TOKEN from GH_TOKEN when no distinct value is supplied
  // (recorded there as SQUAD_COPILOT_TOKEN_PROVENANCE), so the DEFAULT
  // deployment shape is shared. This function stays a pure function of its
  // input object (see the file-level "DETERMINISM IS THE CONTRACT" note): it
  // never reads the environment itself. `resolvePolicyFromEnv` is what
  // computes this from the live GH_TOKEN/COPILOT_GITHUB_TOKEN values; callers
  // that omit it (the static matrix included) get the honest worst-case
  // default rather than a silently optimistic one.
  const copilotTokenShared = opts.copilotTokenShared === undefined ? true : !!opts.copilotTokenShared;

  // Whether the escape hatch (SQUAD_ALLOW_SHARED_COPILOT_TOKEN=true) was used
  // to explicitly accept running an untrusted-input session with a shared
  // Copilot token still exported. Never defaults to true -- an unset/absent
  // value is "not allowed", matching the fail-closed shape everywhere else in
  // this file.
  const copilotTokenSharedAllowed = withheld && copilotTokenShared && !!opts.copilotTokenSharedAllowed;

  // Whether COPILOT_GITHUB_TOKEN is present in the agent's own environment
  // during the agent call. Withholding now covers the Copilot plane too when
  // it carries the shared/derived value (see squad_credential_withhold in
  // worker/lib/squad-credentials.sh), so it is NOT exported while withheld --
  // unless the escape hatch explicitly kept it, which is reported here rather
  // than silently folded into "withheld".  A token that is a genuinely
  // DIFFERENT, separately scoped credential is never touched by withholding
  // and stays present regardless of `withheld`.
  const copilotTokenEnv = !(withheld && copilotTokenShared && !copilotTokenSharedAllowed);

  let reason;
  if (withheld && copilotTokenShared && copilotTokenSharedAllowed) {
    reason =
      `mode '${mode}' runs an untrusted-input prompt to completion before publishing; the git push ` +
      'credential is withheld, but SQUAD_ALLOW_SHARED_COPILOT_TOKEN=true keeps the shared/derived ' +
      'COPILOT_GITHUB_TOKEN exported to the agent -- a documented, explicitly-accepted WEAKENED ' +
      'credential boundary, not full withholding';
  } else if (withheld) {
    reason =
      `mode '${mode}' runs an untrusted-input prompt to completion before publishing; the push ` +
      'credential (including a shared/derived COPILOT_GITHUB_TOKEN, when present) is withheld from ' +
      'the agent and restored before the push';
  } else if (mode === 'ralph') {
    reason = `mode '${mode}' is the only mode that calls Azure and keeps its identity`;
  } else {
    reason = 'credential wiring is unchanged for this mode/source';
  }

  return {
    ghTokenEnv: !withheld,
    gitTokenFile: !withheld,
    credentialHelper: !withheld,
    copilotTokenEnv,
    copilotTokenShared,
    copilotTokenSharedAllowed,
    azureIdentity: mode === 'ralph',
    withheld,
    reason,
  };
}

/**
 * Deny patterns applied to EVERY tier, attended included.
 *
 * These are not "destructive operations a human might approve" -- they are the
 * primitives that would let an agent dismantle the enforcement around it, or
 * walk off with the session's credentials. There is no run in which allowing
 * them is correct, so there is no tier in which they are allowed. Keeping them
 * common is also what makes the two tiers comparable: the difference between
 * attended and autonomous is a documented delta, not a different design.
 *
 *   sudo/su                 privilege escalation
 *   chmod/chown/chattr/     the four ways to undo the read-only mode bits that
 *   setfacl                 squad-policy.sh puts on the governance paths
 *   git config              `credential.helper` is arbitrary code execution
 *                           with the session's token attached
 *   gh auth                 token disclosure / re-auth as another identity
 *   gh secret / gh variable rewriting repository secrets and CI inputs
 */
const COMMON_DENY_TOOLS = [
  'shell(sudo)',
  'shell(su)',
  'shell(chmod)',
  'shell(chown)',
  'shell(chattr)',
  'shell(setfacl)',
  'shell(git config)',
  'shell(gh auth)',
  'shell(gh secret)',
  'shell(gh variable)',
];

/**
 * Additional deny patterns for the autonomous tier.
 *
 * PRD #6 says destructive operations still require the normal human approval
 * gate. There is no gate to reach when nobody is watching, so issue #26's
 * option 1 applies: the operation is UNAVAILABLE instead.
 *
 *   az / kubectl / terraform  infrastructure control planes. The worker holds a
 *   / docker                  user-assigned managed identity; `az` from an
 *                             unattended agent is that identity's full RBAC.
 *   gh api                    the universal authenticated primitive -- DELETE
 *                             /repos/{owner}/{repo} is one call away.
 *   gh repo delete /          irreversible and remote.
 *   gh release delete
 */
const AUTONOMOUS_DENY_TOOLS = [
  'shell(az)',
  'shell(kubectl)',
  'shell(terraform)',
  'shell(docker)',
  'shell(gh api)',
  'shell(gh repo delete)',
  'shell(gh release delete)',
];

/**
 * Flags that no caller-supplied `SQUAD_COPILOT_FLAGS` may contain.
 *
 * `SQUAD_COPILOT_FLAGS` is an operator convenience, not a policy input. Before
 * this change it was the escalation: anyone who could set one environment
 * variable on a dispatch got `--yolo`. It is still honoured for flags that do
 * not touch policy (model selection, logging, effort), and REJECTED -- session
 * aborts, no blanket allow -- for anything that widens the permission surface.
 * The way to widen policy is to change this file and have the change reviewed.
 *
 * Security review of #112/#113 (F2): `--yolo` and `--allow-all` are
 * documented (verified via `copilot --help` against the pinned CLI) as
 * BOTH expanding to the exact same three flags: `--allow-all-tools
 * --allow-all-paths --allow-all-urls`. This list used to carry `--yolo`,
 * `--allow-all` and `--allow-all-paths` -- two of those three expanded
 * flags -- but not `--allow-all-urls`, the third. `--allow-all-tools` is
 * deliberately NOT here: resolvePolicy() always includes it itself (the
 * CLI requires it for non-interactive mode), so rejecting it from operator
 * input would refuse every session. The other two expanded flags have no
 * such justification and must both be rejected, the same as the aliases
 * that expand to them.
 */
const FORBIDDEN_EXTRA_FLAGS = [
  '--yolo',
  '--allow-all',
  '--allow-all-paths',
  '--allow-all-urls',
  '--add-dir',
];

/**
 * Repository paths that an agent session must never be able to change.
 *
 * PRD #6: "Governance paths such as .squad/policies, .squad/agents,
 * .squad/identity, approval/audit state, config, and routing must not be
 * writable by autonomous sandboxed agents."
 *
 * This list is deliberately the SAME for both tiers. Making it laxer for
 * attended runs would reintroduce exactly the asymmetry the PRD forbids, and
 * "the human was watching" is not a reviewable audit trail for a policy
 * rewrite -- a pull request is.
 *
 * One narrow exception is carved out of this set by MUTABLE_GOVERNANCE_PATTERNS
 * below; it is also the same for both tiers.
 */
const GOVERNANCE_PATHS = [
  '.squad/policies',
  '.squad/agents',
  '.squad/identity',
  '.squad/config.json',
  '.squad/routing.md',
  '.squad/casting-policy.json',
  '.squad/casting/policy.json',
  // Issue #113: Squad 0.13.1 ships fixes (#1876, #1898) so the coordinator can
  // persist these two alongside casting/policy.json. They were not previously
  // in this list at all, which meant they were untracked rather than
  // protected -- a silent blind spot for exactly the casting state that
  // policy.json already covered. They are tracked now, under the
  // REPORTED_MUTABLE_GOVERNANCE_PATTERNS class below, not locked: casting is
  // runtime state upstream, so the write must be allowed, just visible.
  '.squad/casting/registry.json',
  '.squad/casting/history.json',
  // Issue #148: Squad 1.0 made registry.json + history.json a transactional
  // pair whose SHA-256s are recorded in this manifest, rewritten in the same
  // transaction. Same class as the pair (reported-mutable, below): a session
  // that legitimately recasts rewrites all three, and all three are reported.
  '.squad/casting/registry-history.commit.json',
  '.squad/memory/config.json',
  '.squad/memory/audit.jsonl',
  '.squad/fact-checker/policy.md',
  '.squad/fact-checker/audit-trail.md',
  '.squad/rai/policy.md',
  '.squad/rai/audit-trail.md',
];

/**
 * The ONE narrow exception to the write lock: an agent's own history file.
 *
 * WHY THIS IS EXCLUDED
 * --------------------
 * `.squad/agents/<name>/history.md` is an APPEND-ONLY WORK LOG, not policy. It
 * records what an agent did; it does not grant an agent anything. Locking it
 * therefore prevents no privilege escalation whatsoever -- it only destroys the
 * audit trail PRD #6 explicitly asks for ("Every lifecycle event is correlated
 * by one stable session/run ID", and auditability generally). A run that cannot
 * record what it did is less auditable, not more governed. Ralph and Watch are
 * autonomous by definition, so "the human can write it up afterwards" is not
 * available on the paths where the record matters most.
 *
 * WHY THE PATTERN IS THIS NARROW, AND NOT `.squad/agents/**`
 * ----------------------------------------------------------
 * `.squad/agents/<name>/charter.md` defines what an agent is PERMITTED TO DO.
 * That is squarely governance: an agent that can rewrite its own charter has
 * rewritten its own authorisation, which is the escalation this whole change
 * exists to prevent. So the exception is anchored at both ends -- exactly one
 * path segment for the agent name, and exactly the filename `history.md`. It
 * matches neither `.squad/agents/security/charter.md`, nor
 * `.squad/agents/history.md`, nor `.squad/agents/a/b/history.md`.
 *
 * EXCLUDED FROM THE LOCK IS NOT EXCLUDED FROM THE DETECTOR
 * -------------------------------------------------------
 * A path that both layers ignore is a foothold. These paths stay in the
 * manifest under a different rule: they must be APPEND-ONLY. The baseline
 * records the SHA-256 and the byte length at hardening time, and verification
 * re-hashes the first `length` bytes -- so an append passes and reports its
 * size, while a truncation or a rewrite of the existing record fails the
 * session exactly like any other governance violation. See
 * worker/lib/squad-policy.sh.
 *
 * Emitted as regular expressions, in a dialect that is simultaneously valid as
 * a JS RegExp, a POSIX ERE (bash `[[ =~ ]]`) and a .NET regex, because all
 * three consume it (this file, squad-policy.sh, scripts/validate.ps1). One
 * pattern, three readers, no restatement to drift.
 *
 * Issue #113: `.squad/memory/audit.jsonl` joins this list for the SAME reason
 * `history.md` is here -- it is an append-only audit trail (`MemoryManager
 * .audit()` in squad-sdk only ever appends a JSON line to it), not policy.
 * What is NOT solved by this list alone is ROTATION: squad-sdk's
 * `rotateAuditIfNeeded()` RENAMES audit.jsonl once it crosses
 * `policy.auditMaxBytes`, and a rename is indistinguishable from "the file was
 * deleted and a new one started" to the prefix-hash check below -- it would
 * fail the session exactly like a real deletion. See pinMemoryAuditConfig
 * below (applied by squad_policy_harden via the `harden-init` subcommand) for
 * how rotation is made impossible for the session instead of merely detected
 * after the fact.
 */
const MUTABLE_GOVERNANCE_PATTERNS = [
  '^\\.squad/agents/[^/]+/history\\.md$',
  '^\\.squad/memory/audit\\.jsonl$',
];

/**
 * Issue #113: a SECOND, DELIBERATELY DIFFERENT exclusion from the write lock.
 *
 * APPEND-ONLY (above) says "this file may only grow, and the bytes already
 * written may never change" -- the right rule for an audit trail or a work
 * log. It is the WRONG rule for state Squad 0.13 legitimately REWRITES, not
 * just appends to:
 *
 *   .squad/casting/policy.json    Squad 0.13.1 (upstream fixes #1876/#1898)
 *   .squad/casting/registry.json  persists casting state here across a
 *   .squad/casting/history.json   session; a coordinator may rewrite the
 *                                 whole file, not append a line to it.
 *   .squad/casting/registry-history.commit.json
 *                                 Squad 1.0 (issue #148): the SHA-256
 *                                 manifest of the registry/history pair,
 *                                 rewritten in the same transaction as the
 *                                 pair it describes. Its transient lock,
 *                                 journal, payload and temp files are NOT
 *                                 governance and are never published -- see
 *                                 squad_casting_transient_install_exclude in
 *                                 worker/lib/squad-pr-content.sh.
 *   .squad/identity/now.md        Squad's "what the team is focused on"
 *                                 pointer, rewritten each session by design --
 *                                 see the identity/ split below.
 *
 * A prefix-hash check would fail every one of these on the first legitimate
 * write. So this class is REPORTED-MUTABLE instead: hashed at baseline the
 * same as everything else, writable for the whole session (chmod u+w, not
 * append-only), and a DIFFERENCE at verify time is never a violation -- it is
 * collected and surfaced in the governance report and the PR body (see
 * squad_policy_reported_changes_report in squad-policy.sh). "Allowed" is the
 * whole point of the class; "invisible" is not, which is why it stays in the
 * manifest and in the diff output instead of simply being left off
 * GOVERNANCE_PATHS.
 *
 * WHY identity/now.md AND NOT THE REST OF identity/
 * --------------------------------------------------
 * `.squad/identity` stays a GOVERNANCE_PATHS entry (the whole directory), and
 * every file under it stays LOCKED by default. `now.md` is carved out, by
 * name, for the same reason squad-sdk's state tools put identity/ in their own
 * mutable allowlist: it is the one file that is supposed to change constantly
 * -- "what is the team focused on right now" is session state, not
 * governance. Everything else under identity/ (identity.md, mission.md, and
 * anything else) is stable governance describing WHO the team is; a session
 * has no more business rewriting that than it does rewriting a charter. The
 * pattern below is anchored to the exact filename for the same reason the
 * append-only history.md pattern is anchored to one path segment: an
 * unanchored `identity/**` would silently re-open the rest of the directory.
 */
const REPORTED_MUTABLE_GOVERNANCE_PATTERNS = [
  '^\\.squad/identity/now\\.md$',
  '^\\.squad/casting/policy\\.json$',
  '^\\.squad/casting/registry\\.json$',
  '^\\.squad/casting/history\\.json$',
  '^\\.squad/casting/registry-history\\.commit\\.json$',
];

function normalizeGovernanceRelPath(relativePath) {
  return String(relativePath === undefined || relativePath === null ? '' : relativePath)
    .replace(/\\/g, '/')
    .replace(/^\.\//, '');
}

/**
 * True when a repository-relative path is a governance path that a session is
 * permitted to APPEND to. Backslashes are normalised so a Windows-produced path
 * classifies the same way as a container-produced one.
 */
function isMutableGovernancePath(relativePath) {
  const p = normalizeGovernanceRelPath(relativePath);
  if (p === '') {
    return false;
  }
  return MUTABLE_GOVERNANCE_PATTERNS.some((pattern) => new RegExp(pattern).test(p));
}

/**
 * True when a repository-relative path is a governance path that a session may
 * freely REWRITE -- not just append to -- with the change reported rather than
 * blocked. See REPORTED_MUTABLE_GOVERNANCE_PATTERNS above for which paths and
 * why.
 */
function isReportedMutableGovernancePath(relativePath) {
  const p = normalizeGovernanceRelPath(relativePath);
  if (p === '') {
    return false;
  }
  return REPORTED_MUTABLE_GOVERNANCE_PATTERNS.some((pattern) => new RegExp(pattern).test(p));
}

/**
 * True when a normalised path is a GOVERNANCE_PATHS entry itself, or sits
 * inside one of its directory entries. This is the question
 * `classify-governance-path` (below) actually needs answered before it can
 * say `locked` -- GOVERNANCE_PATHS is a flat list mixing files
 * (`.squad/config.json`) and directories (`.squad/agents`); a plain string
 * prefix check (`p === entry || p.startsWith(entry + '/')`) covers both
 * shapes without needing to know, ahead of time, which is which.
 */
function isGovernancePath(normalizedPath) {
  return GOVERNANCE_PATHS.some((entry) => normalizedPath === entry || normalizedPath.startsWith(`${entry}/`));
}

/**
 * Security review of #112/#113 (F5, fail-safe half). A path this repo cannot
 * safely reason about as "a plain path inside the checkout" -- absolute,
 * drive-rooted, or containing a `.`/`..` segment -- must classify `locked`
 * regardless of whether it also happens to look like a governance path or
 * not. The alternative (running GOVERNANCE_PATHS prefix matching against an
 * unnormalised traversal string) could, in principle, answer `not-governance`
 * for something that traversal actually resolves INTO a governance path, and
 * fail-open is not an acceptable failure mode for a protection boundary.
 * `classify-governance-path` historically failed safe this way already (the
 * prior reviewer round confirmed it); this function names and keeps exactly
 * that property while F5's fix stops the SAME fail-safe default from also
 * being returned for ordinary, non-traversal, non-governance paths like
 * `.mcp.json`.
 */
function pathLooksUnsafe(normalizedPath) {
  if (normalizedPath.startsWith('/')) {
    return true;
  }
  if (/^[A-Za-z]:[\\/]/.test(normalizedPath)) {
    return true;
  }
  return normalizedPath.split('/').some((segment) => segment === '' || segment === '.' || segment === '..');
}

/**
 * `locked` | `append-only` | `reported-mutable` | `not-governance`.
 *
 * Security review of #112/#113 (F5). Before this function existed, the
 * `classify-governance-path` CLI case defaulted every path that was not
 * append-only or reported-mutable to `locked` -- including paths that are not
 * governance paths AT ALL (`.mcp.json`, `.squad/team.md`,
 * `.squad/decisions.md`, `.squad/ralph-instructions.md`,
 * `.squad/casting-registry.json` all classified `locked` despite appearing
 * nowhere in GOVERNANCE_PATHS, so none of them was ever hashed, manifested, or
 * `chmod a-w`'d). That made the classifier's `locked` answer a false claim of
 * protection rather than a report of one, which is actively worse than
 * answering "I don't know" -- an operator (or `scripts/validate.ps1`) asking
 * "is `.squad/team.md` locked?" got back "yes" for a path
 * `squad_policy_harden` never touches.
 *
 * `locked` now means ONLY "this path is in GOVERNANCE_PATHS (directly, or
 * inside a directory entry) and is not carved out of the write lock by either
 * mutable class" -- i.e. it is an honest, checkable claim again. A path that
 * is not governed at all answers `not-governance`, explicitly, rather than
 * borrowing the locked class's fail-closed shape. Crafted/traversal input
 * (see pathLooksUnsafe) still answers `locked`, unconditionally -- the
 * honesty fix must not reopen the fail-safe behaviour the prior reviewer
 * round already verified for that case.
 */
function classifyGovernancePath(relativePath) {
  const p = normalizeGovernanceRelPath(relativePath);
  if (p === '' || pathLooksUnsafe(p)) {
    return 'locked';
  }
  if (isMutableGovernancePath(p)) {
    return 'append-only';
  }
  if (isReportedMutableGovernancePath(p)) {
    return 'reported-mutable';
  }
  // Security re-review N4. Membership is case-FOLDED (GOVERNANCE_PATHS is a
  // fixed lowercase set, so folding can never produce a false
  // `not-governance`): on a case-insensitive host (Windows, macOS -- where
  // scripts/validate.ps1 runs) `.SQUAD/identity/mission.md` IS the governed
  // file. The two mutable carve-outs above deliberately stay case-SENSITIVE,
  // so a case variant is never excused as writable; it falls through to the
  // fail-safe `locked`. The bare governance root `.squad` answers `locked`
  // too, the same answer `.squad/` already gets.
  const folded = p.toLowerCase();
  if (folded === '.squad' || isGovernancePath(folded)) {
    return 'locked';
  }
  return 'not-governance';
}

const TIER_ATTENDED = 'attended';
const TIER_AUTONOMOUS = 'autonomous';

class AgentPolicyError extends Error {
  constructor(message) {
    super(message);
    this.name = 'AgentPolicyError';
  }
}

function normalize(value) {
  return String(value === undefined || value === null ? '' : value).trim().toLowerCase();
}

/**
 * Split a flag string the way `bash` word-splits an unquoted `$COPILOT_FLAGS`
 * expansion, which is how worker/entrypoint.sh has always passed it to
 * `copilot`. Quoting is NOT honoured here on purpose: pretending to support it
 * would be a lie about how the value is actually used downstream.
 */
function splitFlags(text) {
  return String(text || '')
    .split(/\s+/)
    .filter((token) => token.length > 0);
}

/**
 * Decide the tier. Fail-closed: only an explicitly attended mode dispatched
 * from an explicitly attended source is attended; everything else, including
 * every value this file has never heard of, is autonomous.
 */
function resolveTier(mode, dispatchSource) {
  // Deliberately NOT defaulted to the Dockerfile's `smoke`. An absent mode is an
  // unknown mode, and guessing an attended one for it is exactly the fail-open
  // shape this change exists to remove. worker/entrypoint.sh exports the mode it
  // actually resolved before calling here, so the real default path is unaffected.
  const m = normalize(mode);
  const s = normalize(dispatchSource);

  if (!ATTENDED_MODES.includes(m)) {
    return {
      tier: TIER_AUTONOMOUS,
      reason: m === '' ? 'no mode was declared' : `mode '${m}' runs unattended`,
    };
  }
  if (!ATTENDED_SOURCES.includes(s)) {
    return {
      tier: TIER_AUTONOMOUS,
      reason:
        s === ''
          ? 'no dispatch source was declared, so no human is known to be present'
          : `dispatch source '${s}' is automated`,
    };
  }
  return {
    tier: TIER_ATTENDED,
    reason: `mode '${m}' was started by '${s}'`,
  };
}

/**
 * Validate operator-supplied extra flags. Returns the accepted tokens; throws
 * AgentPolicyError on anything that would widen the permission surface.
 */
function validateExtraFlags(tokens) {
  const rejected = [];
  for (const token of tokens) {
    // `--add-dir /x` and `--add-dir=/x` are the same escalation.
    const bare = token.split('=')[0];
    if (FORBIDDEN_EXTRA_FLAGS.includes(bare)) {
      rejected.push(bare);
    }
  }
  if (rejected.length > 0) {
    throw new AgentPolicyError(
      `SQUAD_COPILOT_FLAGS contains permission-widening flag(s): ${rejected.join(', ')}. ` +
        'Session policy is resolved by worker/lib/agent-policy.js and cannot be widened by ' +
        'environment. Remove the flag(s), or change the policy in code and have it reviewed.'
    );
  }
  return tokens.slice();
}

/**
 * The whole policy for one session.
 *
 * @param {object} input
 * @param {string} input.mode              SQUAD_MODE
 * @param {string} input.dispatchSource    SQUAD_DISPATCH_SOURCE
 * @param {string} input.enableGithubRemote ENABLE_GITHUB_REMOTE ("true"/"false")
 * @param {string} input.extraFlags        SQUAD_COPILOT_FLAGS
 * @param {string} input.executionPlane    SQUAD_EXECUTION_MODE ("sandbox" or "")
 * @param {boolean} [input.copilotTokenShared]        whether COPILOT_GITHUB_TOKEN
 *   equals the git token. Omit to get the honest worst-case default (`true`);
 *   see resolveCredentialProfile.
 * @param {boolean} [input.copilotTokenSharedAllowed] whether
 *   SQUAD_ALLOW_SHARED_COPILOT_TOKEN=true was set to explicitly accept a
 *   shared Copilot token remaining exported.
 * @param {boolean} [input.watchStrictPolicy] issue #112: which argv
 *   worker/squad-agent (the `--agent-cmd` wrapper `watch`/`loop` now run
 *   through) should prefer. Default `false` selects PARITY -- the SAME
 *   effective deny set `--copilot-flags` has always delivered on this path
 *   (squadFlags, below), so turning this file's fix for #112 on does not also
 *   silently start enforcing `shell(git push)` / `shell(gh pr)` against watch
 *   agents that legitimately push and open PRs today. `true` selects STRICT --
 *   the full argv, multi-word deny rules included -- which closes the
 *   `undeliverableViaSquad` gap but is an opt-in tightening, not a default
 *   one, because the wrapper execs `copilot` directly instead of going through
 *   `squad --copilot-flags`'s whitespace split, so either set is deliverable
 *   now; the field only decides which one entrypoint.sh asks for.
 */
function resolvePolicy(input) {
  const opts = input || {};
  const { tier, reason } = resolveTier(opts.mode, opts.dispatchSource);
  const { trust, reason: trustReason } = resolveTrust(opts.dispatchSource);
  const credentialProfile = resolveCredentialProfile({
    mode: opts.mode,
    dispatchSource: opts.dispatchSource,
    copilotTokenShared: opts.copilotTokenShared,
    copilotTokenSharedAllowed: opts.copilotTokenSharedAllowed,
  });

  const denyTools = COMMON_DENY_TOOLS.slice();
  if (tier === TIER_AUTONOMOUS) {
    for (const pattern of AUTONOMOUS_DENY_TOOLS) {
      denyTools.push(pattern);
    }
  }
  // Issue #84 PI-2: applied by TRUST, independent of tier. An attended,
  // trusted (local-cli) run never gets these; every untrusted run does, tier
  // notwithstanding -- an untrusted-input run that happens to be attended is
  // still an untrusted-input run.
  if (trust === TRUST_UNTRUSTED) {
    for (const pattern of UNTRUSTED_INPUT_DENY_TOOLS) {
      denyTools.push(pattern);
    }
  }

  // ENABLE_GITHUB_REMOTE. Copilot CLI 1.0.103 retired the `--remote` /
  // `--no-remote` startup flags; 1.0.116+ refuses to start with either ("--remote
  // was removed. Use /remote on in a session"). Incoming remote CONTROL is now
  // an in-session (/remote on) or /environments setting with no startup flag,
  // so a headless container cannot opt in to it. Issue #171 re-checked 1.0.116
  // for a headless route and found none for a `copilot -p` run: no startup
  // flag, env var or documented settings key, and the startup path exports
  // history as not steerable. The only headless incoming route is the hidden,
  // never-returning `--host-environment` host mode, which cannot share this
  // argv. The variable keeps its name for backward compatibility. What a
  // launch can still say is whether the session syncs its read-only history to
  // the GitHub account:
  // `--sync-session=on|off`, which per `copilot --help` "does not enable
  // incoming control" -- narrower than the old `--remote` default, never
  // wider. The `=value` form keeps it one token, so it survives
  // `squad --copilot-flags`' whitespace split below.
  const syncSession = normalize(opts.enableGithubRemote) !== 'false';

  // `--allow-all-tools` NOT `--yolo`: the CLI documents the former as required
  // for non-interactive mode, while the latter additionally drops path and URL
  // scoping. Path scoping is the half that matters here, so it stays on.
  const flags = ['--allow-all-tools', '--agent', 'squad'];
  flags.push(syncSession ? '--sync-session=on' : '--sync-session=off');
  flags.push('--no-auto-update');
  if (tier === TIER_AUTONOMOUS) {
    // An `ask_user` call with no user is an unbounded hang on a cron job.
    flags.push('--no-ask-user');
  }
  for (const pattern of denyTools) {
    flags.push('--deny-tool', pattern);
  }

  const extras = validateExtraFlags(splitFlags(opts.extraFlags));
  for (const token of extras) {
    flags.push(token);
  }

  // `squad watch` / `squad loop` take the whole flag set as ONE string and split
  // it on /\s+/ before spawning Copilot (verified in @bradygaster/squad-cli:
  // dist/index.js, dist/loop.js, dist/agent-spawn.js and five other call sites
  // all do `options.copilotFlags.trim().split(/\s+/)`). A deny pattern that
  // contains a space -- `shell(git config)` -- is therefore torn into two
  // arguments and silently stops being a deny rule on that path.
  //
  // Rather than pretend, the resolver emits TWO surfaces: the authoritative
  // argv (used wherever the worker invokes `copilot` directly) and the subset
  // that can survive `--copilot-flags`, together with the exact list of
  // patterns that cannot. worker/entrypoint.sh prints that list, so the gap is
  // visible in the session log instead of being a quiet downgrade. See
  // docs/architecture.md: closing it belongs to the Squad runtime, not here.
  const squadFlags = [];
  const undeliverable = [];
  for (let i = 0; i < flags.length; i += 1) {
    if (flags[i] === '--deny-tool' && /\s/.test(flags[i + 1] || '')) {
      undeliverable.push(flags[i + 1]);
      i += 1;
      continue;
    }
    squadFlags.push(flags[i]);
  }

  return {
    tier,
    reason,
    trust,
    trustReason,
    credentialProfile,
    mode: normalize(opts.mode) || 'smoke',
    dispatchSource: normalize(opts.dispatchSource),
    executionPlane: normalize(opts.executionPlane) || 'aca-job',
    denyTools,
    governancePaths: GOVERNANCE_PATHS.slice(),
    mutableGovernancePatterns: MUTABLE_GOVERNANCE_PATTERNS.slice(),
    reportedMutableGovernancePatterns: REPORTED_MUTABLE_GOVERNANCE_PATTERNS.slice(),
    flags,
    // A single shell-ready string. Only safe where the caller can hand it to a
    // process as an argv array; see squadFlagString for the other path.
    flagString: flags.join(' '),
    squadFlags,
    squadFlagString: squadFlags.join(' '),
    undeliverableViaSquad: undeliverable,
    // Issue #112: the two argv variants worker/squad-agent (the `--agent-cmd`
    // wrapper watch/loop run through, so Squad never gets a chance to inject
    // its own `--yolo` on their behalf) can be told to exec `copilot` with,
    // plus the field that picks between them. These are not new policy -- they
    // are the SAME `squadFlags`/`flags` arrays already computed above, named
    // for this specific caller so a reader of worker/entrypoint.sh or
    // worker/squad-agent does not have to already know that "parity" means
    // "the --copilot-flags-survivable subset" to find the right field.
    watchAgentParityArgv: squadFlags.slice(),
    watchAgentStrictArgv: flags.slice(),
    watchAgentPolicyMode: opts.watchStrictPolicy ? 'strict' : 'parity',
    watchAgentArgv: (opts.watchStrictPolicy ? flags : squadFlags).slice(),
    // The SAME policy, for a session supervised by Squad Hub.
    //
    // `--allow-all-tools` exists because a container has no TTY and no
    // approver, so a prompt would hang forever. Squad Hub removes that
    // premise: it puts a human in front of the prompt, from anywhere.
    //
    // Dropping the flag is therefore a TIGHTENING, not a relaxation. Measured
    // against Copilot CLI 1.0.78 over ACP:
    //
    //   * a tool on the deny list raises NO permission request at all -- it is
    //     refused outright ("denied by policy"), so a human is never even
    //     offered the chance to approve something this policy forbids. The
    //     deny list stays a hard floor that the hub cannot lift;
    //   * a tool that is merely ungated DOES raise a request, carrying the
    //     literal command. Those are the decisions a person now makes, and
    //     which previously happened with nobody watching.
    //
    // Everything else is carried over untouched, deny patterns included, so
    // the reviewed policy is still resolved in exactly one place.
    hubArgv: flags.filter((f) => f !== '--allow-all-tools'),
  };
}

/**
 * Read the same policy out of a process environment map. Kept separate from
 * resolvePolicy so the pure function stays pure and testable.
 *
 * Issue #84 follow-up: this is the ONE place that turns the live
 * GH_TOKEN/COPILOT_GITHUB_TOKEN values into the `copilotTokenShared` fact
 * resolveCredentialProfile needs -- resolvePolicy itself never reads the
 * environment (see "DETERMINISM IS THE CONTRACT" above). A provenance of
 * `derived` (worker/entrypoint.sh defaulted COPILOT_GITHUB_TOKEN from
 * GH_TOKEN) is shared by construction even if the two values were since
 * mutated independently; otherwise shared-ness is a plain value comparison.
 * Neither token being present is NOT "not shared" -- it falls through to
 * resolveCredentialProfile's own honest-worst-case default.
 */
function resolvePolicyFromEnv(env) {
  const e = env || {};
  const gitToken = e.GH_TOKEN || e.GITHUB_TOKEN;
  const copilotToken = e.COPILOT_GITHUB_TOKEN;
  let copilotTokenShared;
  if (e.SQUAD_COPILOT_TOKEN_PROVENANCE === 'derived') {
    copilotTokenShared = true;
  } else if (copilotToken !== undefined && gitToken !== undefined) {
    copilotTokenShared = copilotToken === gitToken;
  }
  return resolvePolicy({
    mode: e.SQUAD_MODE,
    dispatchSource: e.SQUAD_DISPATCH_SOURCE,
    enableGithubRemote: e.ENABLE_GITHUB_REMOTE,
    extraFlags: e.SQUAD_COPILOT_FLAGS,
    executionPlane: e.SQUAD_EXECUTION_MODE,
    copilotTokenShared,
    copilotTokenSharedAllowed: normalize(e.SQUAD_ALLOW_SHARED_COPILOT_TOKEN) === 'true',
    // Issue #112: opt-in only. Absent, empty, or anything other than the
    // literal string "true" is PARITY -- the same fail-closed-to-the-narrower-
    // reading the rest of this file applies to every other boolean-flavoured
    // environment input (see ATTENDED_SOURCES' comment above).
    watchStrictPolicy: normalize(e.SQUAD_WATCH_STRICT_POLICY) === 'true',
  });
}

/**
 * Issue #84 PI-1: "Enumerate, from the code, the tool policy actually applied
 * to each dispatch source and each mode." This builds that table by actually
 * RESOLVING every cell through resolvePolicy, rather than describing it in
 * prose that can drift from what the code does. One row per
 * KNOWN_SOURCES x KNOWN_MODES combination.
 *
 * enableGithubRemote/extraFlags/executionPlane are held at neutral defaults
 * ('true' / '' / 'aca-job') for every cell: this table is about what varies by
 * MODE and SOURCE, and holding the other inputs constant is what makes every
 * row comparable to every other row. copilotTokenShared is likewise held at
 * its honest worst-case default (`true`, the documented default deployment
 * shape) rather than an optimistic guess, so the matrix never UNDERSTATES the
 * credential exposure of a withheld cell.
 */
function buildPolicyMatrix() {
  const rows = [];
  for (const dispatchSource of KNOWN_SOURCES) {
    for (const mode of KNOWN_MODES) {
      const policy = resolvePolicy({
        mode,
        dispatchSource,
        enableGithubRemote: 'true',
        extraFlags: '',
        executionPlane: 'aca-job',
        copilotTokenShared: true,
        copilotTokenSharedAllowed: false,
      });
      rows.push({
        dispatchSource,
        mode,
        tier: policy.tier,
        trust: policy.trust,
        flags: policy.flags,
        denyTools: policy.denyTools,
        credentialsPresent: policy.credentialProfile,
      });
    }
  }
  return rows;
}

const POLICY_MATRIX = buildPolicyMatrix();

/**
 * Issue #113 perf follow-up (worker/tests/test_governance_guard.sh timing
 * regression). worker/lib/squad-policy.sh used to fork `node` once PER FIELD
 * it needed (tier, reason, flags, argv, squad-flags, undeliverable,
 * governance-paths, mutable-governance-patterns,
 * reported-mutable-governance-patterns) -- up to nine forks for ONE
 * harden/verify/resolve cycle. `node` startup is a rounding error on Linux CI
 * but measured at several hundred ms to over a second under git-bash on
 * Windows, and this suite's `make_repo`+`harden`(+`verify`) cycle runs that
 * many times over. This function is not a new source of truth: every field it
 * emits is copied verbatim from the SAME `policy` object the single-field
 * subcommands below already read. Those subcommands (`tier`, `governance-
 * paths`, `classify-governance-path`, etc.) are UNCHANGED and still exist on
 * their own -- scripts/validate.ps1 calls several of them directly, and this
 * bundle is additive, not a replacement.
 *
 * Line format (consumed by worker/lib/squad-policy.sh's
 * squad_policy_parse_bundle -- the two must agree):
 *   TIER <tier>
 *   REASON <reason>
 *   FLAGSTRING <flagString>
 *   SQUADFLAGSTRING <squadFlagString>
 *   ARGV <n>\n<n lines>
 *   UNDELIVERABLE <n>\n<n lines>
 *   GOVPATHS <n>\n<n lines>
 *   MUTABLE <n>\n<n lines>
 *   REPORTED <n>\n<n lines>
 * Every scalar above is a single-line value by construction (resolveTier/
 * resolveTrust/validateExtraFlags never emit embedded newlines), so a
 * line-oriented bash reader can parse this without a JSON library.
 */
function serializeGovernanceBundle(policy) {
  const lines = [
    `TIER ${policy.tier}`,
    `REASON ${policy.reason}`,
    `FLAGSTRING ${policy.flagString}`,
    `SQUADFLAGSTRING ${policy.squadFlagString}`,
  ];
  const block = (name, items) => {
    lines.push(`${name} ${items.length}`);
    for (const item of items) {
      lines.push(item);
    }
  };
  block('ARGV', policy.flags);
  block('UNDELIVERABLE', policy.undeliverableViaSquad);
  block('GOVPATHS', policy.governancePaths);
  block('MUTABLE', policy.mutableGovernancePatterns);
  block('REPORTED', policy.reportedMutableGovernancePatterns);
  return `${lines.join('\n')}\n`;
}

/**
 * Issue #113: the audit-rotation pin that used to be an inline `node -e`
 * string in worker/lib/squad-policy.sh, now a named function so the
 * `harden-init` subcommand below can fold it and the governance bundle into
 * the SAME `node` process -- the one fork squad_policy_harden needs. See
 * squad_policy_harden's doc in worker/lib/squad-policy.sh for WHY this pin
 * exists (it disables squad-sdk's own audit.jsonl rotation; verified against
 * @bradygaster/squad-sdk@0.13.1, dist/memory/index.js:
 * `if (maxBytes <= 0) return;` in rotateAuditIfNeeded()).
 *
 * This writes ONLY to the working tree, never to git's index, and is never
 * committed BY THE WORKER: squad_policy_seal_memory_audit_config_pin
 * (worker/lib/squad-policy.sh), called right after this, seals the path out
 * of git staging. The two seals are NOT equally strong. When the path is
 * tracked at HEAD it is reset to the base blob and marked --skip-worktree --
 * an index property that ordinary porcelain (`add -A`, `add -f`, `commit -a`,
 * `reset --hard`, `stash -u`, `clean -fdx`, forced switches) cannot defeat.
 * When it is NOT tracked it is only an ignore rule (`.git/info/exclude`):
 * that stops `add -A`, but a deliberate `git add -f`, a `.gitignore`
 * negation, or `git clean -x` (which deletes the pin) does defeat it. Those
 * defeats are DETECTED while they persist (sampler, per-iteration check in
 * worker/squad-agent, squad_policy_verify), the file is re-pinned if
 * deleted, and this container's own pushes refuse -- but an agent that
 * deliberately commits and pushes the pin itself in watch/loop/triage is
 * not prevented, and one that also undoes it within a single sampler tick
 * is not detected locally either. See the seal's doc for the full statement.
 * squad-sdk 0.13.1 only ever reads
 * this file off disk (no env var, no alternate config path), so the worktree
 * write below is what keeps rotation off.
 */
function pinMemoryAuditConfig(repoDir) {
  const fs = require('fs');
  const path = require('path');
  const target = path.join(repoDir, '.squad', 'memory', 'config.json');
  fs.mkdirSync(path.dirname(target), { recursive: true });
  let config = {};
  if (fs.existsSync(target)) {
    const raw = fs.readFileSync(target, 'utf8');
    if (raw.trim() !== '') {
      config = JSON.parse(raw);
    }
  }
  config.policy = config.policy || {};
  config.policy.auditMaxBytes = 0;
  fs.writeFileSync(target, `${JSON.stringify(config, null, 2)}\n`);
}

// ---------------------------------------------------------------------------
// Model pin (which model each launch runs on)
// ---------------------------------------------------------------------------
// Until this existed, `copilot` was launched with NO `--model` unless an
// operator happened to type one (issue #135), so which model actually ran a
// session was whatever the Copilot CLI's own default was that day -- not a
// decision this repository had made or could audit.
//
// The repository already records its decision per role in
// `.squad/config.json` (`agentModelOverrides[<role>]`, then `defaultModel` --
// Squad's own Layer 0 order). This section reads THAT, once, and turns it into
// the one explicit `--model` every launch passes. It adds no model list of its
// own: a catalog baked into this image would go stale and reject a model the
// repository has legitimately approved, so the only thing checked about a
// model id here is that it is shaped like one (see MODEL_VALUE_PATTERN).
//
// WHICH ROLE. Every session this worker starts runs Copilot as the `squad`
// coordinator agent (`--agent squad` is part of the resolved policy), but the
// two families of launch do different jobs:
//   - watch / triage / loop: Squad's own work monitor. The prompt `squad watch`
//     builds is Ralph's charter ("You are an AI agent ... YOUR CHARTER:
//     <ralph>"; squad-cli 1.0.1, dist/cli/commands/watch/capabilities/
//     execute.js) and `squad loop` documents itself as "Ralph" too, so these
//     run on the `ralph` role's model.
//   - prompt / new-project / smoke (including every session Ralph dispatches,
//     which is a `prompt` session): the coordinator that decides and delegates.
//     Coordination is judgement, so these run on the `lead` role's model.
// The modes that start no Copilot at all (`ralph` the dispatcher,
// `telemetry-smoke`, `shell`) have no role and are not pinned.
//
// There is deliberately NO single model for everything: roles keep their own
// tier, and a repository can move one role without moving the rest.
const MODEL_ROLE_BY_MODE = Object.freeze({
  smoke: 'lead',
  prompt: 'lead',
  'new-project': 'lead',
  loop: 'ralph',
  watch: 'ralph',
  triage: 'ralph',
});

// A model id is a plain token. Same shape worker/lib/dispatch-inputs.js
// enforces on the workflow `model` input, plus the property that matters at
// the argv: it can never start with '-' and be read as a flag.
const MODEL_VALUE_PATTERN = /^[A-Za-z0-9._][A-Za-z0-9._-]*$/;

// `auto` asks Copilot to choose, which is the opposite of a pin. A repository
// that declares it has declined to name a model; that is honoured as "not
// pinned" (and reported as such) rather than passed to `--model` as if it
// were an id.
const MODEL_POLICY_AUTO = 'auto';

const MODEL_PIN_PINNED = 'pinned';
const MODEL_PIN_UNPINNED = 'unpinned';
const MODEL_PIN_NOT_APPLICABLE = 'not-applicable';

function modelRoleForMode(mode) {
  const m = normalize(mode);
  return Object.prototype.hasOwnProperty.call(MODEL_ROLE_BY_MODE, m) ? MODEL_ROLE_BY_MODE[m] : '';
}

function checkModelValue(value, where) {
  if (typeof value !== 'string' || value.trim() === '') {
    throw new AgentPolicyError(`${where} is not a model id (expected a non-empty string); refusing to start.`);
  }
  if (value.startsWith('-')) {
    throw new AgentPolicyError(
      `${where} ('${value}') starts with '-' and would be read as a flag, not a model name; refusing to start.`
    );
  }
  if (!MODEL_VALUE_PATTERN.test(value)) {
    throw new AgentPolicyError(
      `${where} ('${value}') is not a valid model id (letters, digits, '.', '_' and '-' only); refusing to start.`
    );
  }
  return value;
}

/**
 * Every model an OPERATOR asked for, by where they asked: the workflow `model`
 * input (SQUAD_MODEL), a pre-set SQUAD_AGENT_MODEL, Copilot's own COPILOT_MODEL
 * and a `--model` inside SQUAD_COPILOT_FLAGS. Blank values are "not asked".
 * Each one is checked for shape here, so a malformed override is rejected
 * rather than being compared (or passed on) as if it were a model.
 */
function collectOperatorModels(env) {
  const e = env || {};
  const found = [];
  const add = (source, raw) => {
    const value = String(raw === undefined || raw === null ? '' : raw).trim();
    if (value !== '') {
      found.push({ source, value: checkModelValue(value, source) });
    }
  };
  add('SQUAD_MODEL', e.SQUAD_MODEL);
  add('SQUAD_AGENT_MODEL', e.SQUAD_AGENT_MODEL);
  add('COPILOT_MODEL', e.COPILOT_MODEL);

  const tokens = splitFlags(e.SQUAD_COPILOT_FLAGS);
  for (let i = 0; i < tokens.length; i += 1) {
    const token = tokens[i];
    if (token === '--model') {
      if (i + 1 >= tokens.length) {
        throw new AgentPolicyError('SQUAD_COPILOT_FLAGS ends with --model and no model id; refusing to start.');
      }
      i += 1;
      add('SQUAD_COPILOT_FLAGS --model', tokens[i]);
    } else if (token.startsWith('--model=')) {
      const value = token.slice('--model='.length);
      if (value === '') {
        throw new AgentPolicyError('SQUAD_COPILOT_FLAGS has --model= with no model id; refusing to start.');
      }
      add('SQUAD_COPILOT_FLAGS --model', value);
    }
  }
  return found;
}

/**
 * Read the model policy a repository declares in `.squad/config.json`.
 *
 * Returns null when there is no such file (a repository that never declared a
 * policy is not an error). A file that IS there but cannot be read, parsed or
 * understood is an error -- a declared policy that cannot be applied must not
 * quietly become "no policy".
 */
function readSquadModelConfig(repoDir) {
  const fs = require('fs');
  const path = require('path');
  const target = path.join(repoDir, '.squad', 'config.json');
  if (!fs.existsSync(target)) {
    return null;
  }
  let parsed;
  try {
    parsed = JSON.parse(fs.readFileSync(target, 'utf8'));
  } catch (error) {
    throw new AgentPolicyError(
      `.squad/config.json could not be read as JSON (${error.message}); the model policy it declares ` +
        'cannot be applied, and no model is guessed in its place. Refusing to start.'
    );
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new AgentPolicyError(
      '.squad/config.json is not a JSON object; the model policy it declares cannot be applied. Refusing to start.'
    );
  }
  const overrides = parsed.agentModelOverrides;
  if (overrides !== undefined && (overrides === null || typeof overrides !== 'object' || Array.isArray(overrides))) {
    throw new AgentPolicyError(
      '.squad/config.json agentModelOverrides is not an object mapping role -> model; refusing to start.'
    );
  }
  if (parsed.defaultModel !== undefined && typeof parsed.defaultModel !== 'string') {
    throw new AgentPolicyError('.squad/config.json defaultModel is not a string; refusing to start.');
  }
  return { agentModelOverrides: overrides || {}, defaultModel: parsed.defaultModel };
}

/**
 * What a repository's policy says for `role`: null when it says nothing (no
 * config, or no entry and no defaultModel), otherwise
 *   { model, source, generic, auto }
 * where `auto` means the policy explicitly declared 'auto' (Copilot chooses --
 * model is then null) and `generic` means the answer came from the
 * repository-wide `defaultModel` because the role has no entry of its own.
 * The role's own entry wins over `defaultModel`; a role entry that is present
 * but malformed is an error rather than a reason to fall through to the
 * default. An 'auto' in the role's entry does NOT fall through either: it is the
 * role's answer.
 */
function policyModelForRole(config, role) {
  if (!config) {
    return null;
  }
  const keys = Object.keys(config.agentModelOverrides).filter((key) => normalize(key) === role);
  const values = new Set(keys.map((key) => String(config.agentModelOverrides[key]).trim().toLowerCase()));
  if (values.size > 1) {
    throw new AgentPolicyError(
      `.squad/config.json agentModelOverrides names role '${role}' more than once with different models ` +
        `(${keys.join(', ')}); refusing to guess which one applies.`
    );
  }
  let model;
  let source;
  let generic = false;
  if (keys.length > 0) {
    model = config.agentModelOverrides[keys[0]];
    source = `.squad/config.json agentModelOverrides.${keys[0]}`;
    checkModelValue(model, source);
  } else if (config.defaultModel !== undefined) {
    model = config.defaultModel;
    source = '.squad/config.json defaultModel';
    generic = true;
    checkModelValue(model, source);
  } else {
    return null;
  }
  if (normalize(model) === MODEL_POLICY_AUTO) {
    return { model: null, source, generic, auto: true };
  }
  return { model, source, generic, auto: false };
}
/**
 * Decide the one model a session's Copilot launches run on.
 *
 * @param {object} input
 * @param {string} input.mode      SQUAD_MODE
 * @param {object|null} input.config  readSquadModelConfig's result
 * @param {Array<{source:string,value:string}>} input.operator  collectOperatorModels' result
 * @returns {{status:string, role:string, model:string, source:string, declared:string, warning:string}}
 *   `model` is '' unless status is `pinned`. `declared` says what the
 *   REPOSITORY declared for the role -- `model` (a model id), `auto` (an
 *   explicit 'auto': Copilot chooses) or `none` (nothing) -- which is not
 *   always what `status` says, because an operator override can pin a role the
 *   repository left open. `warning` is '' unless the answer rests on a fallback
 *   the repository did not spell out for this role: the repository-wide
 *   `defaultModel` standing in for a role with no entry of its own. It never
 *   changes the answer -- a fallback is still a required model -- it makes the
 *   fallback visible. Throws AgentPolicyError when an operator override
 *   disagrees with the repository policy (or, with no policy, with another
 *   override): there is NO fallback to either side.
 */
function resolveModelPin(input) {
  const opts = input || {};
  const role = modelRoleForMode(opts.mode);
  const operator = opts.operator || [];

  if (role === '') {
    return {
      status: MODEL_PIN_NOT_APPLICABLE,
      role: '',
      model: '',
      source: `mode '${normalize(opts.mode)}' starts no Copilot session`,
      declared: 'none',
      warning: '',
    };
  }

  const declaredPolicy = policyModelForRole(opts.config, role);
  const policy = declaredPolicy && !declaredPolicy.auto ? declaredPolicy : null;
  const auto = declaredPolicy && declaredPolicy.auto ? declaredPolicy : null;
  const declared = policy ? 'model' : auto ? 'auto' : 'none';
  const describe = (list) => list.map((o) => `${o.source}='${o.value}'`).join(', ');
  const fallbackWarning = (value) =>
    declaredPolicy && declaredPolicy.generic
      ? `role '${role}' has no agentModelOverrides.${role} entry in .squad/config.json, so the repository-wide ` +
        `defaultModel '${value}' applies to it. Add an explicit entry to choose this role's model on purpose.`
      : '';

  if (policy) {
    const conflicting = operator.filter((o) => o.value.toLowerCase() !== policy.model.toLowerCase());
    if (conflicting.length > 0) {
      throw new AgentPolicyError(
        `Model override conflict for role '${role}' (mode '${normalize(opts.mode)}'): ${describe(conflicting)} ` +
          `does not match the repository model policy '${policy.model}' (${policy.source}). ` +
          'No model is chosen on the override\'s behalf and there is no fallback: remove the override, ' +
          'or change the policy in .squad/config.json through review. Refusing to start.'
      );
    }
    return {
      status: MODEL_PIN_PINNED,
      role,
      model: policy.model,
      source:
        operator.length > 0
          ? `${policy.source} (operator override ${describe(operator)} matches)`
          : policy.source,
      declared,
      warning: fallbackWarning(policy.model),
    };
  }

  if (operator.length > 0) {
    const distinct = new Set(operator.map((o) => o.value.toLowerCase()));
    if (distinct.size > 1) {
      throw new AgentPolicyError(
        `Conflicting model overrides for role '${role}' (mode '${normalize(opts.mode)}'): ${describe(operator)}. ` +
          'There is no repository model policy to arbitrate and no fallback: set one value. Refusing to start.'
      );
    }
    return {
      status: MODEL_PIN_PINNED,
      role,
      model: operator[0].value,
      source: auto
        ? `operator override ${describe(operator)} (${auto.source} is 'auto', which names no model for role '${role}')`
        : `operator override ${describe(operator)} (the repository declares no model for role '${role}')`,
      declared,
      warning: fallbackWarning("auto"),
    };
  }

  if (auto) {
    return {
      status: MODEL_PIN_UNPINNED,
      role,
      model: '',
      source:
        `${auto.source} is 'auto' for role '${role}': the repository asks Copilot to choose the model, ` +
        'which is NOT a pin',
      declared,
      warning: fallbackWarning("auto"),
    };
  }

  return {
    status: MODEL_PIN_UNPINNED,
    role,
    model: '',
    source:
      `the repository declares no model for role '${role}' (no .squad/config.json agentModelOverrides.${role} ` +
      'and no defaultModel) and no operator override was given',
    declared,
    warning: '',
  };
}
/** resolveModelPin, fed from a process environment and a checked-out repo. */
function resolveModelPinFromEnv(env, repoDir) {
  const e = env || {};
  const operator = collectOperatorModels(e);
  const role = modelRoleForMode(e.SQUAD_MODE);
  // Only a mode that starts Copilot has a policy worth reading (or failing on).
  const config = role === '' ? null : readSquadModelConfig(repoDir);
  return resolveModelPin({ mode: e.SQUAD_MODE, config, operator });
}

module.exports = {
  ATTENDED_MODES,
  ATTENDED_SOURCES,
  KNOWN_SOURCES,
  KNOWN_MODES,
  TRUSTED_SOURCES,
  TRUST_TRUSTED,
  TRUST_UNTRUSTED,
  CREDENTIAL_WITHHOLD_MODES,
  COMMON_DENY_TOOLS,
  AUTONOMOUS_DENY_TOOLS,
  UNTRUSTED_INPUT_DENY_TOOLS,
  FORBIDDEN_EXTRA_FLAGS,
  GOVERNANCE_PATHS,
  MUTABLE_GOVERNANCE_PATTERNS,
  REPORTED_MUTABLE_GOVERNANCE_PATTERNS,
  TIER_ATTENDED,
  TIER_AUTONOMOUS,
  AgentPolicyError,
  resolveTier,
  resolveTrust,
  resolveCredentialProfile,
  isMutableGovernancePath,
  isReportedMutableGovernancePath,
  isGovernancePath,
  classifyGovernancePath,
  resolvePolicy,
  resolvePolicyFromEnv,
  buildPolicyMatrix,
  POLICY_MATRIX,
  serializeGovernanceBundle,
  pinMemoryAuditConfig,
  MODEL_ROLE_BY_MODE,
  MODEL_VALUE_PATTERN,
  MODEL_PIN_PINNED,
  MODEL_PIN_UNPINNED,
  MODEL_PIN_NOT_APPLICABLE,
  modelRoleForMode,
  collectOperatorModels,
  readSquadModelConfig,
  resolveModelPin,
  resolveModelPinFromEnv,
};


// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------
// Exit codes:
//   0   policy resolved; requested field written to stdout
//   78  EX_CONFIG -- the policy could not be applied (rejected flags, bad usage)
//
// There is no exit path that prints a permissive fallback. A caller that cannot
// get a policy out of this file must abort, and worker/lib/squad-policy.sh does.
function main(argv) {
  const what = argv[0] || 'json';
  let policy;
  try {
    policy = resolvePolicyFromEnv(process.env);
  } catch (error) {
    process.stderr.write(`${error.message}\n`);
    return 78;
  }

  switch (what) {
    case 'json':
      process.stdout.write(`${JSON.stringify(policy, null, 2)}\n`);
      return 0;
    case 'flags':
      process.stdout.write(`${policy.flagString}\n`);
      return 0;
    // One token per line, so bash can build a real argv array with
    // `mapfile -t` and multi-word deny patterns survive as single arguments.
    case 'argv':
      process.stdout.write(policy.flags.length ? `${policy.flags.join('\n')}\n` : '');
      return 0;
    case 'squad-flags':
      process.stdout.write(`${policy.squadFlagString}\n`);
      return 0;
    // The policy as a JSON array, for Squad Hub's
    // SQUAD_HUB_AGENT_EXTRA_ARGS_JSON. JSON rather than lines because that is
    // the shape the hub's channel takes, and because it is the encoding that
    // keeps a multi-word deny pattern whole end to end.
    case 'hub-argv-json':
      process.stdout.write(`${JSON.stringify(policy.hubArgv)}\n`);
      return 0;
    case 'undeliverable':
      process.stdout.write(
        policy.undeliverableViaSquad.length
          ? `${policy.undeliverableViaSquad.join('\n')}\n`
          : ''
      );
      return 0;
    case 'tier':
      process.stdout.write(`${policy.tier}\n`);
      return 0;
    case 'reason':
      process.stdout.write(`${policy.reason}\n`);
      return 0;
    case 'governance-paths':
      process.stdout.write(`${policy.governancePaths.join('\n')}\n`);
      return 0;
    // One regular expression per line, matched against a repository-relative
    // path. A governance path that matches is excluded from the write lock and
    // held to the append-only rule instead -- it is NOT excluded from the
    // integrity check. worker/lib/squad-policy.sh is the only consumer that
    // acts on this; scripts/validate.ps1 reads it to assert the boundary.
    case 'mutable-governance-patterns':
      process.stdout.write(`${policy.mutableGovernancePatterns.join('\n')}\n`);
      return 0;
    // Issue #113: the REPORTED-MUTABLE sibling of the command above. One
    // regular expression per line; a governance path that matches is excluded
    // from the write lock AND from the append-only prefix rule -- it may be
    // rewritten freely, and the rewrite is reported rather than blocked. See
    // REPORTED_MUTABLE_GOVERNANCE_PATTERNS for which paths and why.
    case 'reported-mutable-governance-patterns':
      process.stdout.write(`${policy.reportedMutableGovernancePatterns.join('\n')}\n`);
      return 0;
    // `classify-governance-path <relative-path>` ->
    // `append-only` | `reported-mutable` | `locked` | `not-governance`.
    // Exists so a test (and an operator diagnosing a run) can ask the SAME
    // resolver the shell asks, rather than restating the pattern. Security
    // review of #112/#113 (F5): `not-governance` is a new answer -- see
    // classifyGovernancePath's doc for why `locked` used to be returned, and
    // was wrong, for paths outside GOVERNANCE_PATHS entirely.
    case 'classify-governance-path': {
      const target = argv[1];
      if (target === undefined || String(target).trim() === '') {
        process.stderr.write('Usage: agent-policy.js classify-governance-path <repo-relative-path>\n');
        return 78;
      }
      process.stdout.write(`${classifyGovernancePath(target)}\n`);
      return 0;
    }
    // Issue #113 perf: every field `squad_policy_resolve` /
    // `squad_policy_harden` / `squad_policy_verify` read individually above,
    // in ONE process. See serializeGovernanceBundle's doc for the line
    // format and why this exists.
    case 'bundle':
      process.stdout.write(serializeGovernanceBundle(policy));
      return 0;
    // Issue #113 perf: `bundle`, plus the audit-rotation pin
    // (pinMemoryAuditConfig), in the SAME process -- the one `node` fork
    // squad_policy_harden needs instead of four. <repo-dir> is required.
    case 'harden-init': {
      const repoDir = argv[1];
      if (repoDir === undefined || String(repoDir).trim() === '') {
        process.stderr.write('Usage: agent-policy.js harden-init <repo-dir>\n');
        return 78;
      }
      try {
        pinMemoryAuditConfig(repoDir);
      } catch (error) {
        process.stderr.write(`${error.message}\n`);
        return 78;
      }
      process.stdout.write(serializeGovernanceBundle(policy));
      return 0;
    }
    // Issue #84 PI-2: the orthogonal trust axis, read the same way `tier` is.
    case 'trust':
      process.stdout.write(`${policy.trust}\n`);
      return 0;
    case 'trust-reason':
      process.stdout.write(`${policy.trustReason}\n`);
      return 0;
    // Issue #84 PI-3: what credential material this session's wiring holds,
    // as JSON -- the shape worker/entrypoint.sh and its tests both consume.
    case 'credential-profile':
      process.stdout.write(`${JSON.stringify(policy.credentialProfile)}\n`);
      return 0;
    // `1` (true) / `0` (false) on stdout, so bash can use it directly in a
    // condition without parsing JSON:
    //   [[ "$(node agent-policy.js should-withhold-credential)" == "1" ]]
    case 'should-withhold-credential':
      process.stdout.write(policy.credentialProfile.withheld ? '1\n' : '0\n');
      return 0;
    // Issue #84 follow-up (Security blocker): whether COPILOT_GITHUB_TOKEN, as
    // provisioned in THIS environment, carries the git push token's value.
    // Read by worker/entrypoint.sh's fail-closed gate for logging/diagnostics
    // only -- the gate's actual decision uses the same direct env comparison
    // squad-credentials.sh's squad_credential_withhold acts on, so a resolver
    // failure here can never suppress the gate.
    case 'copilot-token-shared':
      process.stdout.write(policy.credentialProfile.copilotTokenShared ? '1\n' : '0\n');
      return 0;
    // Issue #84 PI-1: the resolved source x mode table, as JSON. Not read by
    // any shell script -- it exists for the exhaustiveness test and for an
    // operator who wants the whole matrix in one call rather than one cell.
    case 'matrix':
      process.stdout.write(`${JSON.stringify(POLICY_MATRIX, null, 2)}\n`);
      return 0;
    // Issue #112: the argv worker/squad-agent should exec `copilot` with, as
    // a JSON array -- the shape `SQUAD_AGENT_POLICY_ARGV_JSON` takes, and the
    // one the wrapper's `node -e` parser reads. Which of the two variants
    // (see resolvePolicy's `watchStrictPolicy` doc) depends on
    // SQUAD_WATCH_STRICT_POLICY in the SAME environment this invocation
    // already reads everything else from -- there is no separate flag to this
    // subcommand, because a resolver whose output depended on both its
    // environment AND its argv would be two sources of truth for one answer.
    case 'watch-agent-argv-json':
      process.stdout.write(`${JSON.stringify(policy.watchAgentArgv)}\n`);
      return 0;
    // The two variants individually, for a test (or an operator) that wants
    // to compare them without re-exporting SQUAD_WATCH_STRICT_POLICY and
    // re-invoking the resolver.
    case 'watch-agent-parity-argv-json':
      process.stdout.write(`${JSON.stringify(policy.watchAgentParityArgv)}\n`);
      return 0;
    case 'watch-agent-strict-argv-json':
      process.stdout.write(`${JSON.stringify(policy.watchAgentStrictArgv)}\n`);
      return 0;
    // `parity` | `strict`. worker/entrypoint.sh logs this at session start so
    // which deny set a watch/loop session is actually running under is a
    // fact in the session log, not something an operator has to infer from
    // whether SQUAD_WATCH_STRICT_POLICY happens to be set.
    case 'watch-agent-policy-mode':
      process.stdout.write(`${policy.watchAgentPolicyMode}\n`);
      return 0;
    // The role whose model pins SQUAD_MODE's Copilot launches (`lead` |
    // `ralph`), or an empty line for a mode that starts no Copilot. See
    // MODEL_ROLE_BY_MODE for which mode maps where and why.
    case 'model-role':
      process.stdout.write(`${modelRoleForMode(process.env.SQUAD_MODE)}\n`);
      return 0;
    // `model-pin <repo-dir>`: the ONE model this session's Copilot launches
    // run on, resolved from <repo-dir>/.squad/config.json and the operator's
    // overrides (SQUAD_MODEL, SQUAD_AGENT_MODEL, COPILOT_MODEL, a --model in
    // SQUAD_COPILOT_FLAGS). Six lines, so bash can `mapfile` them whole even
    // when one is empty:
    //   status    `pinned` | `unpinned` | `not-applicable`
    //   role      `lead` | `ralph` | empty
    //   model     the model id when pinned, otherwise empty
    //   source    one human-readable line saying where the answer came from
    //   declared  what the REPOSITORY declared for the role: `model` | `auto`
    //             (Copilot chooses; not a pin) | `none`
    //   warning   empty, or one line when the answer rests on the repository-wide
    //             defaultModel standing in for a role with no entry of its own
    // Exit 78, with nothing on stdout, when an override conflicts with the
    // repository policy or the policy cannot be read: there is no fallback.
    case 'model-pin': {
      const repoDir = argv[1];
      if (repoDir === undefined || String(repoDir).trim() === '') {
        process.stderr.write('Usage: agent-policy.js model-pin <repo-dir>\n');
        return 78;
      }
      let pin;
      try {
        pin = resolveModelPinFromEnv(process.env, repoDir);
      } catch (error) {
        process.stderr.write(`${error.message}\n`);
        return 78;
      }
      process.stdout.write(`${pin.status}\n${pin.role}\n${pin.model}\n${pin.source}\n${pin.declared}\n${pin.warning}\n`);
      return 0;
    }
    default:
      process.stderr.write(
        'Usage: agent-policy.js [json|flags|argv|squad-flags|hub-argv-json|undeliverable|tier|reason|' +
          'trust|trust-reason|credential-profile|should-withhold-credential|copilot-token-shared|matrix|' +
          'governance-paths|mutable-governance-patterns|reported-mutable-governance-patterns|' +
          'classify-governance-path <path>|bundle|harden-init <repo-dir>|' +
          'watch-agent-argv-json|watch-agent-parity-argv-json|watch-agent-strict-argv-json|' +
          'watch-agent-policy-mode|model-role|model-pin <repo-dir>]\n'
      );
      return 78;
  }
}

if (require.main === module) {
  process.exit(main(process.argv.slice(2)));
}
