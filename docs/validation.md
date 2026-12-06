# Validation guide

Use this guide before pushing and after deployment changes. Static checks run offline. Live checks require an ACA deployment.

## Quick start

`scripts/validate.ps1` needs PowerShell 7.2+. Start it with `pwsh`; Windows PowerShell 5.1 (`powershell.exe`) stops at load with a version-mismatch error instead of running any check.

```powershell
# Static validation: PowerShell parse, worker bash -n, secret scan, .NET projects.
# `dotnet build` and `dotnet test` on aspire/Squad.Aca.sln run automatically
# whenever a dotnet SDK is on PATH; without one they report a counted SKIP.
# So does a build whose only errors are NU1101/NU1102: a pinned package that
# nuget.org serves but this machine's configured feed (for example a corporate
# proxy) has not ingested yet. Re-run once the feed carries it.
pwsh -NoProfile -File .\scripts\validate.ps1

# Strict .NET gate (CI): a missing SDK or NuGet feed gap becomes a FAILURE.
pwsh -NoProfile -File .\scripts\validate.ps1 -RunDotnet
```

`validate.ps1` exits non-zero on any failure.

## What `scripts/validate.ps1` checks

| Check | What it does |
| --- | --- |
| PowerShell parse | Parses every `scripts/*.ps1`, including `scripts/lib/`. |
| Host version guard | Asserts `validate.ps1` declares `#requires -Version 7.2` and, when `powershell.exe` is present, that Windows PowerShell 5.1 refuses it at load without running any check (issue #168). |
| Worker `bash -n` | Runs `bash -n` on `worker/entrypoint.sh`, `worker/lib/squad-capability-preflight.sh`, and `worker/lib/ralph-dispatch.sh`. |
| Secret scan | Scans tracked `docs/`, `scripts/`, `worker/`, and `aspire/` for token patterns and credential filenames. |
| Session-managed env parity | Compares session-managed env key lists in `scripts/lib/session-env.ps1` and `worker/lib/ralph-dispatch.sh`. |
| Sync guard enumeration | Verifies `Test-SyncSafety` scans repository-rooted paths before `--sync-all`. |
| Logs fallback + exit code | Exercises `scripts/lib/aca-logs.ps1` against fake `az` paths and Log Analytics fallback. |
| .NET agent libraries | Verifies `aspire/` structure and runs `dotnet build` / `dotnet test` when an SDK is present. |
| Execution provider contract | Exercises `scripts/lib/squad-aca-provider.ps1` against the fake provider. |
| ACA Job adapter | Drives `scripts/lib/providers/squad-aca-job-provider.ps1` against stubbed `az`. |
| ACA Sandboxes provider | Drives `scripts/lib/providers/squad-sandbox-provider.ps1` against stubbed `aca` and shell probes. |
| Emitted-command shell portability | Screens sandbox-provider shell strings with `scripts/lib/squad-shell-portability.ps1`. |
| Sandbox controls | Checks credential delivery, egress policy generation, redaction, quota handling, reaper behavior, and revocation paths. |
| CLI behavior regression | Drives `scripts/squad-aca.ps1` with stub `az`/`gh` binaries and checks exit codes, stdout, and calls. |
| CLI golden gate wiring | Verifies capture cases and committed goldens under `scripts/tests/golden/cli/`. |
| Worker capability tests | Run separately with `bash worker/tests/run-tests.sh`; CI runs them on Linux. |
| Egress honesty | Confirms ACA Jobs report egress as advisory and do not echo manifest host text. |
| Process-isolation report (PC-1) | Confirms `scripts/proc-isolation-report.ps1`'s reader/parser split: exactly one `az` call site, all mutating/exec shapes refused, and yes/no/unknown/not-yet-observed classification against committed fixtures. |

The capability manifest contract is documented in [capability-manifest.md](capability-manifest.md).

## Skip semantics

When a dependency is unavailable, `validate.ps1` reports `[SKIP]` and counts it separately. A skip is not a pass.

```text
  Passed: 149
  Failed: 0
  Skipped: 1

Skipped (NOT passes -- the dependency was missing):
  - Worker-launch detachment is UNVERIFIED: wsl.exe is not on PATH. ...
```

CI runs on hosts with required dependencies. Treat skips in CI as failures to investigate.

## Shell portability of emitted commands

`aca sandbox exec -c '<command>'` runs under `/bin/sh`, which is `dash` on the class image. Every shell string emitted by the sandbox provider is inventoried by `scripts/lib/squad-shell-portability.ps1`.

| Id | Generator | What it is |
| --- | --- | --- |
| `launch` | `New-SandboxLaunchCommand` | Creates the state dir, sources and deletes staged credentials, detaches the worker. |
| `launch-inner` | inner `bash -c` payload | Detached wrapper. |
| `cancel` | `New-SandboxCancelCommand` | Process-group stop and verdict. |
| `poll` | `New-SandboxPollCommand` | Reads phase, exit code, and completion marker. |
| `credential-vault` | `New-SandboxCredentialVaultCommand` | Creates the `0700` directory for credential upload. |
| `logs` | `New-SandboxLogsCommand` | Tails `session.log`. |
| `credential-file` | `New-SandboxCredentialFileContent` | Credential file sourced by launch. |

Validation applies three gates:

1. Static screen in `validate.ps1` for bash-only syntax and non-portable idioms.
2. Anti-drift reflection so every `New-Sandbox*Command` generator is in the inventory.
3. Real-shell syntax checks through `verify-launch-detachment.ps1` with `dash -n` and `bash -n` on Linux/WSL.

Run the real-shell probe when WSL is available:

```powershell
pwsh -NoProfile -File .\scripts\tests\verify-launch-detachment.ps1
```

## Credential handling under a one-hour token

The worker uses a git credential helper that re-reads a `0600` token file on every git operation.

| Suite | What it exercises |
|---|---|
| `worker/tests/test_credentials.sh` | Helper and token file against a local smart-HTTP remote. |
| `worker/tests/test_token_preflight.sh` | Lifetime versus estimated run duration and live credential probe. |
| `worker/tests/test_push.sh` | Exit-code propagation and retry-after-refresh path. |
| `worker/tests/test_credential_withholding.sh` | Partial credential withholding for untrusted `prompt`/`new-project` entrypoints (issue #84): no push credential or working helper while the agent runs, restore before publish, heartbeat never straddles the withhold/restore boundary, and a restore with no withheld token is fatal. Also covers the shared-`COPILOT_GITHUB_TOKEN` follow-up (see below): the token is withheld only when it equals the git push token, restored symmetrically and fatally, an explicit-distinct value is preserved, a full-environment value-scan finds no exported variable equal to the withheld push token, and `squad_copilot_shared_token_gate` fails closed before the agent starts unless `SQUAD_ALLOW_SHARED_COPILOT_TOKEN=true`. |

Run the worker suite on Linux:

```bash
bash worker/tests/run-tests.sh
```

## Source × mode policy matrix and trust axis (issue #84)

| Suite | What it exercises |
|---|---|
| `worker/tests/test_agent_policy.sh` | The `POLICY_MATRIX` built by `buildPolicyMatrix()` agrees, cell by cell, with a freshly resolved policy for every `KNOWN_SOURCES` x `KNOWN_MODES` combination; the trust axis (only `local-cli` trusted) is orthogonal to the attended/autonomous tier and narrows untrusted sources without touching `local-cli`'s effective policy; `UNTRUSTED_INPUT_DENY_TOOLS` never denies bare `git`/`gh`/`npm`/`pip`; space-bearing deny patterns are available in the strict argv while the watch/loop default parity argv preserves the previous single-word effective deny set; credential-withholding profiles per source/mode; the `copilotTokenEnv`/`copilotTokenShared`/`copilotTokenSharedAllowed` credential-profile fields across the matrix (derived/explicit-equal/explicit-distinct/escape-hatch cases resolved from a live environment via `resolvePolicyFromEnv`), and a matrix-wide invariant that `withheld:true` never co-occurs with an unqualified exported shared Copilot token. |

## Closing the Copilot-token gap in partial withholding (issue #84 follow-up)

The default deployment shape sets `COPILOT_GITHUB_TOKEN` to `GH_TOKEN` when no distinct value is supplied, so the original withholding above (which only cleared `GH_TOKEN`/`GITHUB_TOKEN`) left that shared, push-capable value exported under `COPILOT_GITHUB_TOKEN` while an untrusted agent ran. This is closed by provenance recording in `worker/entrypoint.sh`, symmetric withhold/restore of `COPILOT_GITHUB_TOKEN` in `worker/lib/squad-credentials.sh`, a fail-closed `squad_copilot_shared_token_gate` ahead of `squad_credential_withhold` in the `prompt`/`new-project` entrypoint blocks (bypassable only via `SQUAD_ALLOW_SHARED_COPILOT_TOKEN=true`), and the new `agent-policy.js` credential-profile fields above. See `docs/architecture.md`'s "Closing the Copilot-token gap in partial withholding" section for the design.

Mutation-proof targets covered by `worker/tests/test_credential_withholding.sh` (each fails a named, distinct assertion if the mutation were applied — restored in tests with explicit backups, never `git checkout`):

| Target | Mutation | Assertion that fails |
|---|---|---|
| M12 | Drop the Copilot-token unset from `squad_credential_withhold()` | The full-environment value-scan finds `COPILOT_GITHUB_TOKEN` still equal to the withheld push token while the agent runs. |
| M13 | Invert the shared/distinct equality check | An explicit-distinct `COPILOT_GITHUB_TOKEN` gets withheld (it should survive), or a derived/equal one is left exported (it should not). |
| M14 | Remove the fail-closed gate | `squad_copilot_shared_token_gate` no longer exits 78 for an untrusted `prompt`/`new-project` session with a shared token and no escape hatch. |
| M15 | Skip the Copilot token restore step | Post-agent, `COPILOT_GITHUB_TOKEN` remains unset/absent instead of being restored before publish. |
| M16 | Default the escape hatch to on | `SQUAD_ALLOW_SHARED_COPILOT_TOKEN` unset/empty/`false` no longer fails closed; the gate test asserts only the literal string `true` bypasses it. |

The pre-existing M1–M11 mutation-proof targets and their assertions in `test_credential_withholding.sh` and `test_agent_policy.sh` are unchanged by this work.

| `worker/tests/test_dispatch_registry_exhaustiveness.sh` | Scans every production dispatcher (excluding test directories) for literal `SQUAD_DISPATCH_SOURCE=`/`SQUAD_MODE=` assignments and fails if any names a source or mode absent from `agent-policy.js`'s registry — a new dispatcher cannot silently bypass the matrix. |
| `worker/tests/test_squad_model_policy.sh` | Issue #150 role-model alignment: `.squad/config.json`, every charter `## Model`, routing, `ralph-instructions.md`, the operative `squad.agent.md` and the after-agent Scribe spawn (reference plus overlay) agree on `gpt-6.1-sol` (lead/advisor/security/rai/fact-checker), `claude-sonnet-5.5` (engineer/reviewer/devrel/ralph) and `claude-haiku-5.5` (scribe/docs); config keys equal the lowercase agent folders; the Scribe overlay keeps the full reference prompt duties; no silent downgrade; superseded decisions stay labelled. Checks live in `worker/tests/lib/squad-model-policy.js`, which also applies 51 in-memory mutants that must each be rejected. Instruction-level only — it does not prove a runtime honoured a model. |
| `worker/tests/test_model_pin.sh` | The per-role model pin: the role for every mode; absent, matching, conflicting and invalid operator overrides from every source (including `--model=<id>`, repeated, mixed-case, whitespace-separated and quoted forms in `SQUAD_COPILOT_FLAGS`); malformed policy files; and the real `argv` that `copilot` receives from the real `prompt`, `new-project`, `loop` and `watch`/`triage` entrypoint blocks (and through `worker/squad-agent` for watch/loop): exactly one `--model <model>`, right after `-p <prompt>`. The config-derived pin is checked against `.squad/config.json` independently of the resolver (lead and Ralph separately, missing-role `WARNING:`, `auto` versus none), and the WHOLE `copilot` argv is asserted token for token for every mode and every spelling of the model (`--model X`, `--model=X`, repeated, split by other flags, every source at once): exactly one `--model <model>`, a conflicting one (even after a matching one) exits `78` with no launch. Watch/loop run against a stub Squad that stays alive and keeps polling after its agent fails (as Squad 1.0.1 does) to prove a pinned launch failure produces one attempt, one `TERM` to the Squad process the worker owns, the failure latch, the governance checkpoint, a non-zero worker exit, nothing published and no leftover Squad, wrapper or `copilot` process, while an unpinned session still keeps polling. Cancel (`TERM` to the worker) is checked for the same no-failure/no-leak result. When the shipped Squad CLI is available (`SQUAD_CLI_ENTRY=<squad-cli>/dist/cli-entry.js`, or beside `SQUAD_SDK_DIR`) and the host can `execFile` a bash script, the same lifecycle also runs against the real `squad loop` of the pinned bundle (2.0.0); otherwise that part prints a visible `SKIP:` line and the rest still runs -- except in CI (`CI` or `GITHUB_ACTIONS` true), where a skipped real-Squad part FAILS the suite, because the workflow installs the checksum-verified bundle precisely so it runs and an in-suite skip exits `0` past the workflow's `0 skipped` summary. On Windows Git Bash this suite takes about 130 s (over the 120 s Linux per-suite default of `run-tests.sh`, so it defaults to 300 s there; see "Per-suite timeout on Windows Git Bash"), about 25 s on Linux. |
| `worker/tests/test_squad_agent_wrapper.sh` | The watch/loop agent wrapper: single canonical pin, conflicting and malformed `--model`, `COPILOT_MODEL`, the failure record and latch (a second launch exits `78` without running Copilot), clean exit records nothing, and `TERM` forwarding without a recorded failure. |
| `worker/tests/test_signal_forwarding.sh` | Adds the stop-file watcher: `TERM` then `KILL` of only the owned Squad pid and process group, nothing signalled when the file never appears, a bystander process untouched, and the call's status unchanged without a stop file. Real-shell lifecycle: a pinned Squad runs in its own process group (not the supervisor's); when it exits non-zero, is stopped, is wedged past the grace, or the supervisor is cancelled, any process it left in that group is killed and the status is preserved; a clean exit and an unpinned session sweep nothing. Every forwarding case runs for both `TERM` and `INT` and nothing is skipped: each driver is started as a job-control job (a plain `&` starts it with `SIGINT` ignored, which bash cannot trap, on Linux as on Git Bash), a launch check fails the suite if `INT` cannot be delivered at all, an unpinned Squad stand-in that must take `INT` is a Node program run through the same async-fork-plus-exec chain as the entrypoint (Node resets inherited dispositions, as Squad does), the stub records which signal it received (an `INT` must arrive as `INT`, not as a `TERM`), and a pinned cancel is run by `INT` as well. On Git Bash the unpinned Node cases print a `NOTE:` (MSYS `kill` cannot signal a native `node.exe`); the pinned `INT` cancel runs on every host. |
| `worker/tests/test_squad_hub.sh` | Trust-conditioned hub policy: untrusted sources' `hub-argv-json` carries the narrowed untrusted deny patterns; `local-cli`'s does not. A model-required `prompt`/`new-project` session is capability-gated by `squad-hub oneshot --capabilities`: an old stub hub that does not know the flag, a failing or hanging probe, extra output, a probe that exits `0` with a valid answer but leaves a TERM-immune descendant holding its stdout, or any document other than `protocolVersion` `1` with the literal `requiredModel: true` is refused (`78`) with `squad-hub oneshot` never started; a capable stub receives `oneshot` with exactly `SQUAD_HUB_MODEL=<resolved model>` and `SQUAD_HUB_REQUIRE_MODEL=1` scoped to that command, and its exit `78` ends the session after one attempt. The probe is bounded as a tree: with a 3 s probe limit and a 25 s descendant, the probe returns inside its own deadline (not the descendant's), the descendant is gone afterwards, the answer file is removed and, on Linux, a hub that writes without end stops at the 16 KB file cap. The default source pin is `squad-hub@0.7.2`; 0.7.0 and later implement this contract. Older custom images remain capability-gated and fail closed. |

## CLI contract validation

Run golden verification:

```powershell
pwsh -NoProfile -File .\scripts\tests\verify-cli-golden.ps1
pwsh -NoProfile -File .\scripts\tests\verify-cli-golden.ps1 -Update
```

Captures are compared against `scripts/tests/golden/cli/`.

For control-plane changes, compare against another revision:

```powershell
pwsh -NoProfile -File .\scripts\tests\compare-cli-baseline.ps1 -BaselineRef main
```

The comparison drives both revisions through the same stub environment and compares exit code, stdout, stderr, and recorded `az`/`gh`/`squad` argv.

## Worker test harness

Run the worker suite:

```bash
bash worker/tests/run-tests.sh
```

Golden routing decisions live under `worker/tests/expected/`. Regenerate a routing golden only when the decision change is intended:

```bash
node worker/lib/resolve-capability-route.js <repo-with-manifest> --pretty \
  > worker/tests/expected/<golden>.json
```

Declared dependencies use `worker/tests/lib/deps.sh`:

```bash
source "${TEST_DIR}/lib/deps.sh"
require_deps node git
```

| Suite | Declared dependencies |
| --- | --- |
| `test_capability_routing.sh` | `node` |
| `test_egress_honesty.sh` | `node` |
| `test_git_checkout.sh` | `git` |
| `test_parse_capabilities.sh` | `node` |
| `test_preflight.sh` | `node` |
| `test_ralph_dispatch.sh` | `node`, `mktemp`, `date` |
| `test_run_tests.sh` | `env`, `find` |
| `test_agent_policy.sh` | `node` |
| `test_model_pin.sh` | `node` |
| `test_dispatch_registry_exhaustiveness.sh` | `node`, `grep` |
| `test_credential_withholding.sh` | `node`, `git`, `openssl` |
| `test_squad_model_policy.sh` | `node` |

A missing dependency exits `77` and is counted as a skip:

```text
SKIP: test_parse_capabilities.sh — missing node
```

Run the suite on Linux or WSL:

```powershell
wsl -d Ubuntu -e bash -c 'cd /path/to/repo && bash worker/tests/run-tests.sh'
```

Use a checkout path that contains no digits when running redaction assertions.

### Windows Git Bash: environment-dependent cases are skipped

The full `run-tests.sh` suite is authoritative on Linux, WSL and CI. Git for Windows' bash (MSYS2) cannot provide the primitives some cases test, so under `uname -s` of `MINGW*`, `MSYS*` or `CYGWIN*` those cases print an explicit line and are counted, instead of failing for reasons unrelated to the code under test:

```text
SKIP (no real symlinks, Windows Git Bash): corpus/symlink-inside-tree: resolver says ...
```

| Reason in the `SKIP (...)` line | Why Git Bash cannot run the case |
|---|---|
| `no real symlinks` | `ln -s` copies the target unless Windows developer mode and `MSYS=winsymlinks:nativestrict` are set, so symlink-refusal and symlink-escape cases cannot build their fixture. |
| `no POSIX file modes` | NTFS has no `0700`/`0600`/`-x`. Scripts that insist on a private work directory or token file refuse to run (exit `78`), and permission-denial checks cannot be arranged. |
| `no pgrep/pkill` | Git for Windows ships neither, so process-group orphan checks cannot observe anything. |
| `MSYS path translation` / `MSYS vs native path form` | MSYS rewrites arguments such as `--command-prefix /squad`, and native `node.exe` prints `C:\...` paths where the expectation is an MSYS `/tmp/...` path. |
| `grep CR-pattern quirk` | Git Bash `grep` does not match a literal CR pattern the way GNU grep on Linux does. |
| `POSIX-only suite` | Whole-file skip (exit `77`) for `test_fixture_backend_timeout.sh`, which needs a bash backend executable by native `node.exe`. |

Rules the harness enforces, so a skip can never hide a Linux regression:

- Every skip goes through `skip_case` / `skip_suite` in `worker/tests/lib/assert.sh` and `worker/tests/lib/platform.sh`, guarded by `is_windows_git_bash`, which reads only `uname -s`. Off Windows those helpers FAIL the case rather than skip it.
- `run-tests.sh` prints `Case skips (Windows Git Bash only): N` after the `Suites:` line. Linux and CI report `0`. The `Suites: P passed, F failed, S skipped.` line and the exit status are unchanged; whole-file skips still count in `S`.
- The unit tests in `worker/tests/test_run_tests.sh` stub `uname` to prove the predicate is false for `Linux` and true for `MINGW64_NT`.

#### Per-suite timeout on Windows Git Bash

`run-tests.sh` kills a suite that has not finished within `SQUAD_ACA_TEST_SUITE_TIMEOUT` seconds. With the variable unset (or set but empty) the limit is 120 s on Linux, WSL and CI, and 300 s on Windows Git Bash. Git Bash runs the same suites several times slower: `test_model_pin.sh` alone takes about 131 s there and was killed at 120 s although it passes when given the time, and `test_session_deadline.sh` and `test_governance_guard.sh` also run at about 120 to 130 s. An explicit `SQUAD_ACA_TEST_SUITE_TIMEOUT=<seconds>` wins on every host. The summary names the value in force after the `Suites:` and `Case skips` lines, whose formats are unchanged. The unit tests in `worker/tests/test_run_tests.sh` stub `uname` to prove both defaults and that an explicit value wins:

```text
Per-suite timeout: 300s (Windows Git Bash default)
Per-suite timeout: 120s (default)
Per-suite timeout: 600s (SQUAD_ACA_TEST_SUITE_TIMEOUT)
```

On a slower Git Bash host, raise it, for example `SQUAD_ACA_TEST_SUITE_TIMEOUT=600`.

## PowerShell validation in CI

The `powershell-validation` job runs `scripts/validate.ps1` on `windows-latest`. The check is offline and uses pwsh 7 plus Git Bash preinstalled on the runner.

## Worker image build in CI

The `worker-image` job builds `worker/Dockerfile` on `ubuntu-latest` with the repository root as context (as `scripts/deploy.ps1` does) and runs `worker/tests/image-smoke.sh` against it. The smoke checks the pinned Squad, Copilot and squad-hub versions, the squad-hub `oneshot` and `hooks` verbs, `gh`/`az`/`git`, the scanner-fix overlay floors (issue #189: every Azure CLI Python pin in `worker/build/az-python-overlay.txt` is installed at or above its floor and `pip check` passes; every npm package the Dockerfile overlays resolves at or above its floor), that the Squad bundle is still root-owned with no write bits after the overlay, that `gpg`, `ssh` and the build-time helpers are gone while `gpgv` stays, the runtime users, that every shipped script, catalog and telemetry lock is unwritable by `squad`, and the telemetry smoke end to end: `npm ci` of the committed lock as `squad`, then the script embedded in `worker/entrypoint.sh` exporting to a local OTLP/HTTP receiver that must receive authenticated traces, metrics and logs. It needs Docker, so it is not a `run-tests.sh` suite. Build images only on a runner or with `az acr build`, both of which use the image's default package sources.

## Static checklist

- [ ] `.\scripts\validate.ps1` passes.
- [ ] Execution provider contract and CLI behavior regression sections report 0 failures.
- [ ] If the control plane changed, `.\scripts\tests\compare-cli-baseline.ps1 -BaselineRef main` exits 0.
- [ ] `bash -n worker/entrypoint.sh` passes.
- [ ] `node --check worker/lib/parse-capabilities.js` passes.
- [ ] `node --check worker/lib/resolve-capability-route.js` passes.
- [ ] `config/sandbox-classes.json` parses as JSON.
- [ ] `bash worker/tests/run-tests.sh` passes on Linux/WSL with 0 failed and 0 skipped.
- [ ] Secret scans are clean.
- [ ] `.\scripts\validate.ps1 -RunDotnet` passes when .NET changes are included.

## Live deployment checklist

- [ ] `squad-aca doctor` validates local repo, GitHub, Azure, ACA, and Aspire config.
- [ ] `squad-aca telemetry smoke` emits known-good logs/traces/metrics visible in Aspire.
- [ ] `scripts/start-session.ps1 -Mode smoke -RunCopilotSmoke` starts and exits cleanly.
- [ ] `caj-squad-aca-session` template env is identical before and after dispatch.
- [ ] A session that omits `SQUAD_PROMPT` does not inherit a previous prompt.
- [ ] Re-running `scripts/deploy.ps1` succeeds and updates the existing Aspire app.
- [ ] A `prompt` session opens a PR on `squad/<session>`.
- [ ] Ralph dispatch labels an actionable issue with `squad-aca:dispatched` after a confirmed start.

## Credential and access validation

### OTLP authentication

```powershell
Select-String -Path scripts\deploy.ps1 -Pattern 'AUTHMODE','BrowserToken','ApiKey','Unsecured'
```

Live check:

```powershell
az containerapp show -n ca-squad-aca-aspire -g <rg> `
  --query "properties.template.containers[0].env[?starts_with(name,'DASHBOARD__')]"
```

Expected modes are `DASHBOARD__FRONTEND__AUTHMODE=BrowserToken` and `DASHBOARD__OTLP__AUTHMODE=ApiKey`.

### OTLP ports

OTLP ports `18889` and `18890` are internal-only. UI port `18888` is external.

```powershell
az containerapp show -n ca-squad-aca-aspire -g <rg> `
  --query "properties.configuration.ingress.additionalPortMappings"
```

### RBAC / identity scope

The user-assigned managed identity holds `AcrPull` on the registry and `Container Apps Jobs Operator` scoped to the session job. `deploy.ps1` reconciles resource-scoped assignments on each run.

### Secret scans

```powershell
pwsh -NoProfile -File .\scripts\validate.ps1
git grep -nIE "gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}|-----BEGIN [A-Z ]*PRIVATE KEY-----"
```

Verify ignore rules:

```powershell
git check-ignore .azure deploy.outputs.json .env
```

### Token separation

GitHub API work and Copilot headless auth can use separate tokens: `GITHUB_TOKEN`/`GH_TOKEN` and `COPILOT_GITHUB_TOKEN`.

### Rotation

```powershell
squad-aca secrets rotate --github-token <token> --copilot-token <token>
```

Re-run `scripts/deploy.ps1` to rotate the OTLP API key and dashboard browser token.

### Public repo sync guard

```powershell
Set-Content .env "GITHUB_TOKEN=ghp_<redacted-example-token>"
squad-aca sync --sync-all
Remove-Item .env
```

Override only for known-private repos with `SQUAD_ACA_ALLOW_UNSAFE_SYNC=1`.

### Image pinning

Check `worker/Dockerfile` pins:

- base image `node:24-bookworm-slim` (Node 24 LTS), pinned by digest (`@sha256:f3690d9d…`, resolved from Docker Hub on 2026-12-02); the deployed worker `squad-worker:ecb203d` (`sha256:42b00e28…`) was built from it in ACR and smoke-tested live. Dependabot proposes newer digests; odd-numbered, non-LTS Node majors are declined;
- Copilot CLI `1.0.121` from the SHA-256-pinned `github/copilot-cli` release binary (`copilot --no-auto-update --version`);
- Squad `2.0.0` from the `github/squad` release bundle `squad-linux-x64.tar.gz` (SHA-256 `fc17a80671653c74d2acfb49e1e5d4139ffee14d16fb3698f3c0a48913d4806f`, verified with `sha256sum -c` at build time; `squad --version` and `/opt/squad/BUNDLE-INFO.json` report it);
- Squad Hub `0.7.4` (GitHub release commit pinned by `SQUAD_HUB_SPEC` in `worker/Dockerfile`). Existing deployments retain their installed version until the worker image is rebuilt and rolled out.

The Aspire Dashboard image is pinned to `mcr.microsoft.com/aspire/dashboard:17.0.0`, identically in `scripts/deploy.ps1`, `aspire/Squad.Aca.AppHost/AppHost.cs` and `appsettings.json`. `validate.ps1` checks four things:

- the three tags agree;
- none of them floats;
- the tag's major version matches `Aspire.Hosting.AppHost`;
- nothing references the legacy `mcr.microsoft.com/dotnet/aspire-dashboard` repository.

Aspire 17 moved the image to `aspire/dashboard`. The legacy repository, including its `:latest` tag, stays on the 13.x servicing line, so you won't find 17.x tags there. When you bump `Aspire.Hosting.AppHost`, bump all three dashboard tags together after checking the `aspire/dashboard` tags on MCR.

`validate.ps1` also has a "Dependency pins" section. It statically asserts that every `uses:` ref in `.github/workflows` is a 40-hex commit SHA with a `# vX.Y.Z` comment, that `actions/checkout`, `actions/github-script` and `azure/login` each resolve to one reviewed SHA, that `.github/dependabot.yml` is version 2 with `github-actions`, `nuget` and `dotnet-sdk` updates, and that `worker/telemetry/package.json` pins exact OpenTelemetry versions whose `package-lock.json` is registry-neutral: no entry has a `resolved` URL, the lock contains no registry URL at all, and every entry carries a sha512 `integrity` hash. npm therefore fetches each pinned version from whichever registry the environment is configured for (a maintainer's proxy, or the image's default registry in CI, ACR Tasks and Azure Container Apps) and rejects any tarball whose hash differs. The telemetry smoke installs that lock with `npm ci --ignore-scripts`; it never resolves OpenTelemetry packages at run time. The lock is not Dependabot-managed because an update would rewrite it with registry-specific `resolved` URLs: refresh it by hand, strip `resolved`, keep sha512 integrity, and re-run the smoke.

## Optional .NET/Aspire validation

Requires the .NET 11 SDK pinned by `aspire/global.json`.

```powershell
cd aspire
dotnet build .\Squad.Aca.sln
dotnet test --solution .\Squad.Aca.sln
dotnet list .\Squad.Aca.sln package --vulnerable --include-transitive
dotnet list .\Squad.Aca.sln package --deprecated --include-transitive
```

## Rollback and recovery

If validation fails after a deploy or config change, follow [rollback.md](rollback.md).

## Known limitations

- Live telemetry and session checks require an ACA deployment and Azure credentials.
- `bash -n` requires `bash` on PATH.
- `worker/tests/run-tests.sh` is authoritative on Linux/WSL/CI. On Windows Git Bash it runs, but skips the environment-dependent cases listed under "Windows Git Bash: environment-dependent cases are skipped".
- `scripts/validate.ps1` is Windows-only and requires PowerShell 7.2+ (`pwsh`). Windows PowerShell 5.1 aborts mid-run with `NativeCommandError` once a redirected native call writes to stderr, so the script declares `#requires -Version 7.2` and 5.1 stops at load instead.
- Secret scans are pattern-based.
- **Externalized Squad state not supported:** Squad on ACA requires the Squad team state to live in the repository's own `.squad/` directory. squad-aca clones a repo into an ephemeral container, hardens and commits/pushes `.squad/` in that checkout only — if the real state lives elsewhere, the governance lock and audit trail protect a directory that does not hold it. `.squad/config.json` is only "live" to Squad itself (and to squad-aca's detection) when it has both a numeric `version` and a string `teamRoot`; anything else (no config.json, or one missing either field) is ordinary local state. Given a live config: `stateLocation: "external"` (written by `squad externalize`) or a `teamRoot` other than `.` (a satellite/remote team root) are both refused. `squad-aca doctor` reports this as a failed "Squad state location" check rather than using the worker's exit 78; `squad-aca run` refuses to start through a PowerShell `throw` (exit 1) with a message naming the cause; the worker (`entrypoint.sh`) detects it right after cloning the repo, before `squad init`, the health gate, or policy hardening, and fails closed with exit 78. The remedy is to run `squad internalize`, or point `teamRoot` back at `.`, before dispatching to ACA. See issue [#117](https://github.com/swigerb/squad-on-aca/issues/117).

## Workflow files must parse

`validate.ps1` parses every file under `.github/workflows/` and asserts each one has a trigger and at least one job. Every `run:` block is extracted and checked with `bash -n`.

Build multi-line strings inside a `run:` block with `printf`:

```bash
body="$(printf '%s\n\n%s\n' \
  'A heading' \
  '| a | table |')"
```

## Process isolation report (PC-1, issue #86)

`scripts/proc-isolation-report.ps1` is a read-only harvester: it lists recent
executions of the session job and scans their already-written console logs
for `worker/lib/proc-isolation-probe.sh`'s single output line. It never
starts, deploys, or execs into anything.

```powershell
# Offline, from a saved log excerpt (no Azure call at all):
pwsh -NoProfile -File .\scripts\proc-isolation-report.ps1 -Fixture .\path\to\log.txt

# Live, read-only (lists executions, reads their logs):
pwsh -NoProfile -File .\scripts\proc-isolation-report.ps1 -ResourceGroupName <rg> -NamePrefix <prefix> -SubscriptionId <sub>
```

Reported `sameUidEnvironReadable` values:

| Value | Meaning |
| --- | --- |
| `yes` | A scanned execution's log shows the probe found the child's `/proc/<pid>/environ` readable by the same-uid parent. |
| `no` | A scanned execution's log shows the probe found it unreadable. |
| `unknown` | The probe ran but could not classify readability. |
| `not-yet-observed` | No execution log scanned contains the probe's line at all — most commonly because the worker image has not been redeployed since the probe was added. This is the expected result until the next operator deploy. |

A "live read unavailable" failure (exit 2) is distinct from `not-yet-observed`
(exit 0): the former means the read itself could not be attempted or
completed (unreachable subscription, missing extension); the latter means the
read succeeded and simply found no evidence yet. See
[security-report.md](security-report.md) for the full mechanism, ordering
guarantee, and the explicit PC-2 decision.

### The wire-shape contract (R1–R4, security revision on issue #86)

An earlier revision's live `not-yet-observed` result was not actually
evidence: `worker/entrypoint.sh` decorated the probe's line through its own
`log()` helper (a fixed `"[squad-on-aca] "` prefix), and the reader never
pinned a log format, leaving Azure's `text` default in effect (which prepends
its own ISO-8601 timestamp to every line). The parser's match was fully
anchored (`^SQUAD-PROC-ISO v1 ...`), so neither shape could ever match — the
prior "not yet observed" answer only proved the parser could not see what was
there, not that the probe hadn't run. See
[security-report.md](security-report.md#process-isolation-inside-the-container-pc-1-issue-86)'s
retraction section for the full account. This revision fixes both halves and
pins the contract between them:

* **R1 — no log decoration.** `worker/entrypoint.sh` calls the probe
  library's raw `squad_proc_iso_run` directly (not routed through `log()`),
  so the probe library alone owns the exact bytes it emits.
* **R2 — the parser's unwrap order.** `scripts/lib/proc-isolation-parser.ps1`
  reduces each scanned line to content in a fixed order before the strict,
  full-line-anchored v1 match: (a) if the line is valid JSON, unwrap
  `Log`/`log`/`Message`/`message` (first string match wins) — JSON with none
  of those fields is treated as unrelated and never matched; (b) strip **at
  most one** leading ISO-8601 timestamp; (c) strip **at most one** literal
  `"[squad-on-aca] "` prefix, kept only for backward compatibility with logs
  captured before this fix shipped. There is no permissive `.*` anywhere in
  this file — every strip is a fixed, bounded shape, which is why
  mid-sentence prose, a truncated line, a future `v2` schema line, and
  unrelated JSON all correctly fail to match (see the `negative-*` fixtures
  under `scripts/tests/fixtures/proc-isolation/`).
* **R3 — the reader pins `--format json`.** `scripts/lib/proc-isolation-reader.ps1`
  explicitly passes `--format json` on the one `containerapp job logs show`
  call site, so it actually requests the wire shape (`{"Log": ..., "TimeStamp": ...}`
  per line) the parser is built to unwrap, rather than depending on the
  command's own default.
* **R4 — an end-to-end contract test.** `scripts/validate.ps1`'s "Process-isolation
  R4 end-to-end contract" section runs the *shipped* `worker/lib/proc-isolation-probe.sh`
  under a real `bash`, then feeds its exact emitted bytes into the *shipped*
  `scripts/lib/proc-isolation-parser.ps1` three ways — raw, wrapped in a JSON
  envelope, and legacy-prefixed — asserting `Observed` and every field each
  time. This is a `[SKIP]` (never a silent pass) when `bash` is not on `PATH`,
  matching the honesty rule `worker/tests/lib/deps.sh` already established
  for the worker suite.

## Shipped image layout

`worker/tests/test_image_layout.sh` builds a directory shaped like the worker image and runs the dispatcher from it with no `--catalog` override.

`scripts/deploy.ps1` builds with the repository root as context and `--file worker/Dockerfile <repoRoot>` so `config/sandbox-classes.json` can be copied into the image.

Relevant image paths:

```text
/usr/local/lib/squad-on-aca/
sandbox-classes.json
squad-dispatch.js
```

## Manifest path implementation

`CAPABILITY_MANIFEST_PATH` resolution lives in `worker/lib/locate-manifest.js`. The resolver requires it as a module, and the preflight executes it as a CLI.

`worker/tests/test_manifest_path_corpus.sh` runs each corpus row through both entry points.

| Locator exit | Meaning | Preflight |
|---|---|---|
| `0` + a path on stdout | present | proceeds with that path |
| `0` + empty stdout | contract violation | `69` |
| `3` | absent | `0`, skipping |
| `4` | unsafe | `78`, invalid or unsafe |
| `64`, `70`, `1`, anything else | unclaimed | `69` |

`69` means the image is incomplete. `78` means the manifest is invalid for the session.
