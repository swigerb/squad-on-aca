# Security

Squad on ACA runs an AI coding agent against your repository, in your Azure subscription, with credentials that can push branches and open pull requests. Treat the ability to start a run as the thing worth controlling.

For the full posture and verification evidence, see the [security report](security-report.md).

## Who can start a run

Everything is gated on access to **this repository**.

| Route | Who |
|---|---|
| Apply the `squad-aca` label to an issue | Collaborators with **Triage** or above |
| Comment `/squad-aca <instruction>` or `@squad-on-aca-control-plane <instruction>` | **Owner, organisation member, or collaborator** |
| Run the workflow manually | Collaborators with **Write** or above |
| Ralph's poll | Only issues that already carry the label |

Full detail: [actions-trigger.md](actions-trigger.md#who-may-trigger-a-run).

`CONTRIBUTOR` is not a permission. GitHub reports it for commit history, not current access, and it is not accepted by the comment gate.

Squad Hub grants nothing here. Its desktop/mobile action opens a GitHub request made by that person's GitHub account; this repository still decides whether the run starts.

## Azure access

The user-assigned managed identity holds only:

```text
AcrPull on the registry
Container Apps Jobs Operator on the session job (resource-scoped)
```

GitHub Actions reaches Azure through OIDC federation. No Azure credential is stored in the repository.

Every mode except `ralph` removes `IDENTITY_ENDPOINT`, `IDENTITY_HEADER`, `MSI_ENDPOINT`, `MSI_SECRET`, `IMDS_ENDPOINT`, and `AZURE_CLIENT_ID` before any background child or agent starts. `ralph` is the only mode that calls Azure.

## Agent tool policy

`worker/lib/agent-policy.js` resolves one policy before any agent starts. The default for unrecognised source or mode is fail-closed (`autonomous` and untrusted).

All sessions run Copilot without `--yolo`, `--allow-all`, `--allow-all-paths`, or `--allow-all-urls`. `--allow-all-tools` is still present because Copilot CLI requires it for non-interactive mode; deny rules are the enforcement surface and take precedence.

`SQUAD_COPILOT_FLAGS` may add non-policy extras such as model or log-level flags. The resolver and the `squad-agent` wrapper refuse permission-widening flags before `exec copilot`.

### watch/loop wrapper

Squad CLI 0.13.1, 1.0.1 and 2.0.0 still inject `--yolo` with `--additional-mcp-config` when they build its own Copilot command for `watch` and `loop` (2.0.0: `watch/index.js` and `loop.js` in the release bundle). The worker therefore passes:

```text
--agent-cmd /usr/local/lib/squad-on-aca/squad-agent
```

The wrapper is the last gate before `exec copilot`. It parses `SQUAD_AGENT_POLICY_ARGV_JSON`, rejects missing or malformed policy, rejects permission-widening argv, runs the shared `.mcp.json` gate (`squad_policy_mcp_config_gate` in `worker/lib/squad-policy.sh`), and adds `--additional-mcp-config @<repo>/.mcp.json` only when the current digest matches the sealed baseline. If `.mcp.json` changes during a hardened session, the wrapper exits `78` instead of loading it. A wrapper that cannot find the library beside it also exits `78`.

### Direct sessions (`prompt`, `new-project`, `smoke`)

These modes run `copilot -p` themselves, not through the wrapper, and the cloned workspace is not a folder Copilot trusts, so it would not auto-load the workspace `.mcp.json`. They still need the `squad_state` MCP server, but they never load a server definition from the repository: the file is attacker-controlled on an untrusted branch, and an MCP server command runs outside Copilot's shell deny rules with the session's Git credentials in its environment. The digest check the watch/loop wrapper uses only detects a change after hardening; it cannot tell a hostile initial `.mcp.json` from a good one.

`worker/entrypoint.sh` therefore calls `squad_policy_state_mcp_config` (`worker/lib/squad-policy.sh`) once, right after hardening and before any of these launches, and adds `--additional-mcp-config @<state-dir>/direct-mcp-config.json` to the argv all three share. That worker-owned file holds exactly one server and nothing from the workspace:

```json
{"mcpServers":{"squad_state":{"command":"/usr/local/bin/squad","args":["state-mcp","--team-root","<repo>"],"env":{},"tools":["*"]}}}
```

`<state-dir>` is the session's private policy state directory (`$HOME/.squad-policy/<session>`, mode `0700`, never inside the checkout), the same place as the other harden-time tripwire files; the file holds no secrets. The command is the image's `squad` by absolute path (root-owned `/opt/squad-<version>`, linked from `/usr/local/bin/squad`), `--team-root` points the server at the cloned workspace's `.squad` state, and the workspace `.mcp.json` is never read, hashed or passed on these paths, whatever it contains. The file is written through a temporary name and renamed into place, set read-only, and read back byte for byte before its path is used. A builder that cannot do this (a relative or missing `squad`, a `squad` inside the workspace, a state directory it cannot create or that lies inside the checkout, a target that is a symbolic link or directory, a failed write, a file that does not read back as written) ends the session with `78` before Copilot starts. A workspace with no `.mcp.json` still gets `squad_state`. Hub-supervised `prompt` and `new-project` sessions run through `squad-hub oneshot` and do not take this argv.

Residual: the state directory belongs to the same uid as the agent, so the file is protected by the same tripwire-grade hardening as the other state-dir files, not by the root-owned sealed store. Verification and use are one path and no agent code runs between them, but a same-uid replacement in the gap between the read-back and Copilot's own read of the file is not prevented by a pathname check.

The cloned workspace is deliberately not added to Copilot's `trustedFolders`: that would let any file in an untrusted repository register MCP servers and commands. The worker-owned file is loaded instead.

`worker/squad-agent` (`watch`, `loop`, `triage`) is unchanged by this: it still passes the repository `.mcp.json` behind the digest gate, which pre-dates the direct-session change. It has the same exposure on an untrusted branch; see the adjacent finding in [security-report.md](security-report.md).
### PARITY vs strict watch/loop policy

By default, watch/loop uses **PARITY** mode: the wrapper enforces the same single-word deny subset the old `squad --copilot-flags` path could effectively deliver. Multi-word deny rules are explicitly announced as not enforced on that path. They include rules such as `shell(git config)`, `shell(gh auth)`, `shell(gh api)`, `shell(git push)`, and `shell(gh pr)`.

Set `SQUAD_WATCH_STRICT_POLICY=true` to use the full argv from `agent-policy.js`, including multi-word deny rules.

## Governance classes

Classes are defined in `worker/lib/agent-policy.js` and applied by `worker/lib/squad-policy.sh` and `scripts/validate.ps1`.

| Class | Exact paths |
| --- | --- |
| Locked | `.squad/policies`; `.squad/agents` except existing `.squad/agents/<name>/history.md`; `.squad/identity` except `.squad/identity/now.md`; `.squad/config.json`; `.squad/routing.md`; `.squad/casting-policy.json`; `.squad/memory/config.json`; `.squad/fact-checker/policy.md`; `.squad/fact-checker/audit-trail.md`; `.squad/rai/policy.md`; `.squad/rai/audit-trail.md` |
| Append-only | `.squad/agents/<name>/history.md`; `.squad/memory/audit.jsonl` |
| Reported-mutable | `.squad/casting/policy.json`; `.squad/casting/registry.json`; `.squad/casting/history.json`; `.squad/identity/now.md` |

Locked paths are made read-only and any content, add, delete, or committed change fails the session. Append-only files may only grow from the harden-time prefix. Reported-mutable files may change, but the change is listed in the governance report and appended to the PR body when the entrypoint creates the PR.

### Session-only memory audit pin

`.squad/memory/config.json` holds a session-only pin (`policy.auditMaxBytes = 0`) that keeps squad-sdk from rotating the append-only audit log. The worker never commits it. It lives in the working tree and is sealed out of git staging by `squad_policy_seal_memory_audit_config_pin`. The seal's strength depends on whether the repository already tracks the path:

- **Tracked at the base commit.** The index entry is reset to the base blob and marked `--skip-worktree`. That is an index property: `add -A`, `add -f`, `commit -a`, `reset --hard`, `stash -u`, `clean -fdx` and forced branch switches leave the pin out of every commit. Only a deliberate `update-index --no-skip-worktree` exposes it, and that is detected.
- **Not tracked.** The path is ignored through `.git/info/exclude`. That stops `add -A` but **not** a deliberate `git add -f`, a mid-session `.gitignore` negation, or `git clean -x`, which deletes the pin. Making this an index property was evaluated and rejected: intent-to-add plus `--skip-worktree` breaks `stash`, `reset --hard` and `pull --rebase`.

Both seals are backed by continuous controls:

- The in-session sampler re-checks the seal every interval and remembers any break, so undoing it before verification does not hide it.
- The sampler re-pins the file within one interval if it is deleted or replaced, so rotation stays off for the whole session. Deleting the untracked pin is reported. Deleting the tracked pin, or changing its content in either case, is a violation.
- `worker/squad-agent` refuses (`78`) to start any watch/loop/triage iteration on a broken seal or an un-pinned file.
- Worker-generated `pre-commit` and `pre-push` hooks refuse a commit whose index carries the pin, and a push whose **range** of newly-pushed commits carries it on any commit -- not only the tip -- bounded by the session's recorded base commit, or by every ancestor of the pushed ref when no base was recorded (a new/unborn branch). Installation of these hooks is skipped, and logged but otherwise silent, in three cases: `core.hooksPath` is already set to something else; the checkout is a linked git worktree (hooks are shared with the common directory); or the repository already has a foreign `pre-commit`/`pre-push` hook without this session's marker (common in any repo using husky or lefthook). In each of these cases the prevention layer for an accidental, non-`--no-verify` commit or push is simply absent for that repository -- detection (the sampler and `squad_policy_verify`) is unaffected and remains active.
- `squad_push_branch` refuses (`78`, nothing pushed) every push the container makes. This includes the shutdown checkpoint, which skips its push instead. This backstop also walks the commit range being published, the same way the hooks do, so a mid-range commit that slipped past `--no-verify` is still caught here even if it was later undone by a further commit.
- git's own "use `-f`" and "`--sparse`" hints are switched off in the clone.

**Residual risk:** an agent can still publish the pin deliberately in a mode where it holds the push credential (watch/loop/triage), by using `commit --no-verify` and `push --no-verify`, removing the hooks, or calling the API directly. That is not prevented. It is detected, and fails the session, if the break is still present at verification, lasts long enough for one sampler tick (default 1 second) or one `squad-agent` iteration check, or if any commit still reachable from HEAD at verify time ever carried the pin -- the commit-range walk above -- even one later undone by a further ordinary commit; that ordinary case is caught because the offending commit survives in local history and on the remote, and the range walk finds it there. The one window this does not close is narrower than that: a scripted stage, commit (`--no-verify`), undo and push (`--no-verify`) that finishes and is rewritten out of local history -- not merely undone by a further commit -- inside a single sub-second tick leaves nothing in the checkout to detect; only the remote branch shows it. This is the same single-uid boundary as every other governance path.

**Accepted (security review finding 5):** with the tracked seal, git refuses a `checkout`, `merge`, `rebase` or `pull` that would change `.squad/memory/config.json`, including under `-f`, because the working tree differs from the index on purpose. This is accepted because it fails safe: the operation stops and nothing is published. git still prints its generic "commit your changes or stash them" advice for that refusal. For the tracked seal neither route exposes the pin: `commit -a`, `add -A`, `add -f` and `stash -u` all leave it out of the index. Only `update-index --no-skip-worktree` exposes it, and that is detected. The two hints that name an actual bypass are switched off in the clone: the "use `-f`" hint (`advice.addIgnoredFile`) and the "`--sparse`" hint (`advice.updateSparsePath`). An upstream that legitimately changes this file during a session is not a supported workflow; the session's own policy forbids changing it.

**Closed (security review finding 6):** the publication backstop runs inside `squad_push_branch` (and the checkpoint push), not only in `commit_and_push_if_needed`, so no push the container makes can bypass it.

## Trust boundary

The agent runs as the unprivileged `squad` uid after `runuser`. Before that drop, the root entrypoint starts a sealer that creates a root-owned `0711` directory under `/run`. The harden-time governance baseline, `.mcp.json` digest, and base commit are written there as root-owned `0644` files. They are readable by design; the threat model is tampering, not secrecy.

The agent uid cannot write, rename, create, or delete files in that sealed store. Verification requires the in-memory baseline and the sealed copies to agree. Governance reports are also appended to the sealed store, including on exit-`78` violation paths.

Residual risks are documented in the [security report](security-report.md#residual-risks).

## Secrets

- Job credentials are Container Apps secrets, referenced rather than inlined.
- `deploy.outputs.json` is git-ignored. Keep it private.
- Use `-UseKeyVault` for Key Vault-backed secrets.
- `squad-aca sync --sync-all` blocks obvious secret files and inline tokens before staging.

## Reporting a vulnerability

Please report privately:
<https://github.com/swigerb/squad-on-aca/security/advisories/new>.

Do not open a public issue for a suspected vulnerability.

## Worker image vulnerability scan (issue #159)

Microsoft Defender for Containers may not report findings for this registry. In the reference deployment it was enabled with registry vulnerability assessment on, but Azure Resource Graph returned no container image assessments or sub-assessments. Scan the image you deploy explicitly, by digest, with an ACR Task, so the scan runs in Azure and pulls nothing to your machine. Save this as `task.yaml` in an empty directory:

```yaml
version: v1.1.0
steps:
  - cmd: {{.Run.Registry}}/squad-worker@sha256:<digest>
    entryPoint: /bin/true
  - cmd: aquasec/trivy:<version> image --scanners vuln --image-src docker --no-progress --format table --severity CRITICAL,HIGH {{.Run.Registry}}/squad-worker@sha256:<digest>
    timeout: 2400
```

Run `az acr run -r <registry> -f task.yaml <that directory>`. The first step pulls the image onto the task host, and Trivy reads it from there. On Windows, the az log printer can fail on Trivy's table characters while the run itself succeeds. Fetch the raw log from the run's `listLogSasUrl` instead.

The worker build runs `apt-get upgrade`, so a rebuild picks up Debian fixes that are not yet in the pinned base. Three other trees in the image come from someone else's release: the Azure CLI's private Python (`/opt/az`), the base image's npm, and the Squad release bundle. When one of them carries a package whose fix is released but not yet shipped by that upstream, the image raises the package to a hash-pinned floor at build time (issue #189):

- Python floors live in `worker/build/az-python-overlay.txt`: exact pins with the sha256 of every wheel pip may pick, installed with `--require-hashes --no-deps --only-binary :all:` and followed by `pip check`.
- npm packages are swapped by `worker/build/npm-package-overlay.sh`, which verifies the tarball's sha512 before extracting it and fails the build if any dependent's range, or the new package's own dependencies, would be unmet. The Squad bundle is put back root-owned and read-only afterwards.
- A package already at or above its floor is left alone, so an upstream release that ships the fix turns the step into a no-op, never a downgrade. Drop a floor once its upstream ships the fix.

The image also leaves out tooling the worker never uses. `openssh-client` is not installed, because every clone is HTTPS. `gnupg` is purged once the gh keyring and the Azure CLI are installed, together with everything only it pulled in (`dirmngr`, `gpg-agent`, `libsqlite3-0`, `libreadline8`, ...). apt keeps `gpgv` for its signature checks. The Azure CLI's Python has no `_sqlite3` or `readline` module either before or after the purge, so the CLI loses nothing.

Trivy 0.77.0, HIGH and CRITICAL only. The counts move with Trivy's vulnerability database, so the same digest scores differently on different days:

| Image | Scanned | Findings | CRITICAL | With a fixed version |
|---|---|---|---|---|
| Worker before #189 (`sha256:4a14c3ca…`) | at deploy | 151 | 4 | 27 |
| Worker with #189, deployed (`sha256:42b00e28…`) | at deploy | 130 | 1 | 19 |
| `squad-worker-python` on that worker (`sha256:319cb75b…`) | at deploy | 137 | 2 | 19 |
| Worker, same digest | 2026-12-04 | 122 | 1 | 19 |
| Worker, same digest, with the [VEX file](vex/squad-images.openvex.json) | 2026-12-04 | 117 | 0 | 18 |
| `squad-worker-python`, same digest | 2026-12-04 | 129 | 2 | 19 |
| `squad-worker-python`, same digest, with the VEX file | 2026-12-04 | 123 | 1 | 18 |

Fixed by the overlays: `cross-spawn` 7.0.6 → 7.1.2 (CRITICAL, Windows-only), npm's `tar` 7.5.22 → 7.5.24, `cryptography` 48.0.1 → 50.0.2, `urllib3` 2.7.0 → 2.8.0, `semver` 3.0.4 → 3.1.3 and `oauthlib` 3.2.2 → 4.0.1. Removed with the unused tooling: the `openssh-client` and `libsqlite3-0` CRITICALs and the HIGH findings of the purged packages.

### What remains, and what we do about each item

Nothing that remains can be fixed by raising a package in this image. The worker's 122 findings on 2026-12-04, every one accounted for:

| Source | Findings | Fixed version |
|---|---|---|
| Debian bookworm packages: krb5 (56, 14 in each of four libraries), curl and libcurl (15), util-linux (8), git (6), expat (5), perl (4), ncurses (3), systemd (2), gzip, acl, OpenLDAP and zlib (1 each) | 103 | None released for bookworm: Debian lists each as `affected` or `fix_deferred` (zlib: `will_not_fix`) |
| npm's bundled `tar` 7.5.24 | 18 | `tar` 8 only |
| `setuptools` 70.3.0, as recorded by pip in the Azure CLI | 1 | 78.1.1 |

The `sandbox-python-3-12` image (`worker/images/python/Dockerfile`) has the same 122 plus seven more Debian findings with no fixed version: `libsqlite3-0` (six, including the CRITICAL CVE-2025-7458) and `libncursesw6` (one). It installs them again because CPython's `sqlite3`, `readline` and `curses` modules link against them, and its build-time smoke test imports `sqlite3` and `readline`.

Per item, with the evidence and the point at which to look again:

| Item | Evidence | Disposition | Look again when |
|---|---|---|---|
| `zlib1g` 1:1.2.13.dfsg-1+deb12u1, CVE-2023-45853 (CRITICAL) | The overflow is in MiniZip (`contrib/minizip`). Debian ships MiniZip as the separate `libminizip1` package, which neither image installs; there are no MiniZip files in either image. Debian's tracker marks bookworm `<ignored>` ("contrib/minizip not built and src:zlib not producing binary packages"); trixie has the fix. | Not affected: VEX `vulnerable_code_not_present` | zlib1g changes version, or the base moves to trixie |
| `libtinfo6`, `ncurses-base`, `libncursesw6` 6.4-4, CVE-2025-69720 (HIGH) | The flaw is in the `infocmp` program (`progs/infocmp.c`), which only `ncurses-bin` ships. These are the shared libraries and the terminfo data. | Not affected: VEX `vulnerable_code_not_present` | ncurses changes version |
| `ncurses-bin` 6.4-4, CVE-2025-69720 (HIGH) | Essential: apt warns "The following essential packages will be removed." The worker never runs `infocmp`, and an agent that could run it on crafted input already has command execution as that user. Debian: `<no-dsa>` for bookworm and trixie; fixed in sid (6.6+20251231-1). | Not affected: VEX `vulnerable_code_not_in_execute_path` | ncurses changes version |
| `setuptools` 70.3.0, CVE-2025-47273 (HIGH) | Not installed. 70.3.0 is the version pip 26.3 records in `pip/_vendor/vendor.txt` for the `pkg_resources` module it vendors. The path traversal is in `setuptools.package_index`, which pip does not vendor (none under pip in either image). pip closed [pypa/pip#14318](https://github.com/pypa/pip/issues/14318) and [pypa/pip#14224](https://github.com/pypa/pip/issues/14224) without changing the pin; dropping the `pkg_resources` backend is [pypa/pip#13317](https://github.com/pypa/pip/issues/13317). | Not affected: VEX `vulnerable_code_not_present` | pip drops `pkg_resources` or raises the pin |
| npm's `tar` 7.5.24, 18 findings (HIGH) | Fixed only in `tar` 8; [isaacs/node-tar#482](https://github.com/isaacs/node-tar/issues/482) closed without a 7.x backport. npm 11 and 12 require `tar` ^7. The code is reachable (npm extracts packages at runtime), so VEX does not apply. Measured alternatives are below. | Track upstream (#193): [npm/cli#10404](https://github.com/npm/cli/issues/10404), [npm/pacote#549](https://github.com/npm/pacote/pull/549), [nodejs/node-gyp#3396](https://github.com/nodejs/node-gyp/pull/3396) | npm releases a version on `tar` 8 |
| `libsqlite3-0` 3.40.1-2+deb12u2, python image only, CVE-2025-7458 (CRITICAL) and five HIGH | CPython's `sqlite3` module needs it, and an agent can run SQL through it, so the code is present and reachable. CVE-2025-7458 requires running arbitrary SQL statements. Debian: `<no-dsa>` (minor issue) for bookworm; fixed in trixie (3.46.1-7+deb13u2). | Accepted risk, no VEX | A bookworm point release fixes it, or the base moves to trixie (#194) |
| The other 99 Debian findings | Debian has not released a bookworm fix. The worker build runs `apt-get upgrade`, so a rebuild picks up each fix once Debian ships it. Bookworm is in Debian LTS until 2028-06-30. | Accepted; rebuild on Debian point releases | Debian ships a fix, or the base changes (#194) |

### Applying the VEX file

[`docs/vex/squad-images.openvex.json`](vex/squad-images.openvex.json) records the four "not affected" statements above in OpenVEX. Copy it into the ACR Task directory and add `--vex /workspace/squad-images.openvex.json` to the Trivy step. Things to know:

- Its products are `pkg:oci/squad-worker` and `pkg:oci/squad-worker-python`. Trivy matches them only against an image scanned by registry digest. A locally built tag, such as CI's `squad-worker:ci`, has no registry digest, so the file filters nothing there.
- Each statement names the exact package version. When Debian or pip ships a new version, the finding returns until someone checks that the reasoning still holds and adds the new version.
- Verified on 2026-12-04 with Trivy 0.77.0: the worker went from 122 findings to 117 (CRITICAL 1 → 0), and the python image from 129 to 123 (CRITICAL 2 → 1, the sqlite CVE). A copy of the file with a different `zlib1g` version left the zlib CRITICAL in place, and scanning an unrelated image (`python:3.12-slim-bookworm`) with the file changed nothing.

### Alternatives evaluated

Everything below was built and scanned in ACR Tasks on 2026-12-04 (Trivy 0.77.0, HIGH and CRITICAL unless noted), so nothing ran against public registries from a workstation. The base-image rows rebuild only the worker's tools layer on each base: `apt-get upgrade`, curl, git, gh, the Azure CLI, then the gnupg and openssh purge. They leave out the Squad and Copilot bundles and the overlays, so they compare bases, not finished workers. The bookworm control's 103 OS findings match the deployed worker's.

| Alternative | What we measured | Verdict |
|---|---|---|
| Rebuild the Debian packages from source | Trivy reports a Debian CVE that has no fixed version against every version of that package, so a rebuilt `zlib1g` or `ncurses-bin` still matches. A renamed package would only hide the finding from the scanner. For zlib and ncurses the vulnerable code is already absent or unused, which VEX records. | No |
| Build SQLite from upstream for the python image | Not built. CVE-2025-7458 affects SQLite 3.39.2 through 3.41.1, so a current upstream build would fix it. But the scanner cannot see an unpackaged library, and we would own SQLite's security releases ourselves. trixie ships a fixed Debian build that the scanner keeps tracking. | No; prefer the base change in #194 |
| Remove the affected package | `ncurses-bin` is Essential: apt warns "The following essential packages will be removed." Removing pip from `/opt/az` breaks `az extension add resource-graph`, which fails with `ERROR: An error occurred. Pip failed with status code 1.`. CPython links `libsqlite3-0` and `libncursesw6`, and the python image's smoke test imports `sqlite3` and `readline`. `entrypoint.sh` runs `npm ci`, so npm must stay. | No; VEX where the code is absent |
| Raise npm's `tar` within 7.x | Done in #189: 7.5.22 → 7.5.24 (19 findings → 18). 7.5.24 is the last 7.x release. | Shipped |
| Swap `tar` 8 into npm 11.21.3 | `npm pack` fails with `npm error tar.c(...).on is not a function` (`pacote/lib/dir.js:82`). `npm install semver@7.6.3` exits 1 and installs nothing. Trivy reports 0 tar findings for this broken tree. | No |
| Build npm from the open upstream branches | npm/cli `deps/tar-8` with npm/pacote#549 and nodejs/node-gyp#3396 gives npm 12.2.3 bundling only tar 8.1.2. install, ci, pack, diff and global install all work. npm's tar, pack and diff tests pass 224/224, libnpmdiff passes 61/61, and node-gyp compiles and loads a native addon. 0 tar findings. Evidence posted on [npm/cli#10404](https://github.com/npm/cli/issues/10404#issuecomment-7418285087). | Works, but unreleased and unreviewed upstream; wait for a release (#193) |
| Base: Debian trixie (`node:24-trixie-slim`) | 92 findings, 0 CRITICAL; OS 66 vs 103 (all severities: 395 vs 517). The zlib CRITICAL and the 56 krb5 findings are gone. util-linux and `libsqlite3-0` findings remain. The Azure CLI installs only through the bookworm apt repo (`azure-cli 2.94.0-1~bookworm`); see Azure/azure-cli#32069. A bare `python:3.12-slim-trixie` scans 54/0 against 86/2 for bookworm. | Candidate (#194) |
| Base: Ubuntu 24.04 | 26 findings, 0 CRITICAL, and no OS findings at HIGH or CRITICAL. That is partly because Trivy uses Ubuntu's own severity ratings; 34 OS findings remain at all severities (bookworm: 517). Node has to be copied in from the node image. | Candidate (#194) |
| Base: Azure Linux 3.0 (`azurelinux/base/nodejs:24`, tools via `tdnf`) | 7 findings, 0 OS. npm belongs to the `nodejs-npm` RPM, so Trivy skips it: an extracted copy shows `tar` ×19 and `undici` ×4. Its npm (11.19.1) and gh (2.102.0) trail Debian's. | Candidate, with an extra npm scan step (#194) |
| Base: Alpine, distroless, Chainguard | Squad 2.0.0 ships only a glibc bundle, and there is no Azure CLI apk. Distroless has no npm or shell. Chainguard has no Azure CLI, and its npm 12.2.3 still bundles `tar` 7.5.21. | No |

Revisit the statements and this section on any of the "look again" triggers above.

## Squad install supply chain (issue #148)

The worker image installs Squad 2.0.0 from the official `github/squad` GitHub release, not from npm. `worker/Dockerfile` pins `SQUAD_VERSION` and `SQUAD_SHA256` (the value published in that release's `SHA256SUMS.txt` for `squad-linux-x64.tar.gz`), downloads the archive to a file, and verifies it with `sha256sum -c` before `tar` touches it, so a mismatch fails the build. Nothing is piped into a shell. The bundle is extracted to `/opt/squad-<version>` (linked as `/opt/squad` and `/usr/local/bin/squad`), chowned `root:root`, and has every write bit stripped, so neither runtime user can change it. Nothing is fetched at runtime. `.github/workflows/worker-tests.yml` installs the same bundle the same way, reading the version and checksum from the Dockerfile.

Squad 1.0's casting commit manifest, `.squad/casting/registry-history.commit.json`, is governance in the same reported-mutable class as `registry.json` and `history.json`: writable, and every change is reported. Its transient lock, transaction journal, payload directory and temp files are not governance and are added to the checkout's local-only `info/exclude`, so they never fail a session and are never published.