# Squad on Azure Container Apps

<p align="center">
  <img src="docs/images/squad-on-aca-logo.jpg" alt="Squad on Azure Container Apps logo" width="320">
</p>

Run Brady Gaster's Squad on Azure Container Apps (ACA): one isolated ACA job execution per Squad session, GitHub-hosted code and state, GitHub session history sync, and centralized Aspire telemetry.

## See it in action

https://github.com/user-attachments/assets/53e4b61f-a737-40c4-ac58-64729def4714

A 3-minute tour: `squad-aca doctor`, a session dispatched to its own ACA job, the job locking itself down before the agent starts, approvals answered from [Squad Hub](https://github.com/swigerb/squad-hub) on the desktop and a phone, the security and observability story, the issue-label trigger, and the pull request that comes back.

## What you get

| Capability | ACA implementation |
| --- | --- |
| One Squad team per remote session | Manual ACA job execution (`caj-squad-aca-session`) |
| Ralph scheduler | Scheduled ACA job (`caj-squad-aca-ralph`) polls every 5 minutes and starts ACA session jobs |
| OpenAI Codex runner (opt-in) | A separate [Codex deployment](docs/codex-aca-setup.md) pairs a 15-minute Ralph poller with zero to three queue-triggered sessions. Each uses the .NET 10 SDK and publishes to an isolated PR branch. |
| Pod/container mode | `SQUAD_DEPLOYMENT_MODE=squad-per-pod` and `SQUAD_POD_ID=<session>` by default |
| GitHub session history sync | Copilot CLI runs with `--sync-session=on` by default (read-only; `ENABLE_GITHUB_REMOTE=false` sends `--sync-session=off`; the variable keeps its old name for compatibility). Copilot CLI 1.0.103 removed the `--remote` startup flag and 1.0.116 has no startup flag, environment variable or settings key that enables incoming `/remote` control, so a headless session cannot accept it ([#171](https://github.com/swigerb/squad-on-aca/issues/171)) |
| GitHub-backed code | Each session clones `owner/repo`, works in an isolated workspace, and can push a branch/PR |
| Monitoring | Standalone Aspire Dashboard on ACA as the default OTLP sink, with OTLP API-key auth and browser-token UI auth |
| Unattended work | ACA watcher app running `squad watch --execute` through the `squad-agent` wrapper |
| Secure image pulls | ACR plus user-assigned managed identity |
| Token storage | ACA secrets by default; optional Key Vault references with `-UseKeyVault` |
| Second execution plane (opt-in preview) | ACA Sandboxes behind `SQUAD_ACA_ENABLE_SANDBOX`, for per-session isolation and default-deny egress. Off by default; ACA Jobs stay the default and rollback path |
| Agent tool policy | Every session resolves an `attended` or `autonomous` tier before any agent starts; unattended runs do not receive destructive infrastructure verbs. Copilot CLI is invoked without `--yolo`; see [docs/runbook.md § watch/loop policy](docs/runbook.md#watchloop-policy) for the watch/loop wrapper and parity-vs-strict behavior |
| Governance-path protection | `.squad/` policy, identity, and audit state is made read-only and hash-verified for the session; a violation fails the run and pushes nothing |
| Event-driven trigger | A GitHub Actions workflow (`squad-dispatch.yml`) fires on an issue label or a `/squad-aca` comment, federates to Azure by OIDC, and starts the ACA session job. Actions is the trigger transport; the decision, lease, and run stay in Azure |
| Duplicate-dispatch protection | A durable lease is claimed before compute is requested, shared by the CLI, Ralph, the watcher, and the Actions trigger (`squad-aca leases`) |
| Callable as an agent (opt-in) | Exposed as a Microsoft Agent Framework `AIAgent` (`Microsoft.Agents.AI` 1.28.0) in `aspire/Squad.Aca.Agents.MAF`, over a framework-free `ISquadAgent` contract |
| CI/CD | GitHub Actions workflow with Azure OIDC login |

## Quick start

```powershell
.\scripts\deploy.ps1 -SubscriptionId "<azure-subscription-id>" -DefaultRepository "<github-owner>/<repo>"
.\scripts\squad-aca.ps1 install-command
```

Open a new terminal after `install-command`, then run from any repository:

```powershell
squad-aca init --owner "<github-owner>" --name "my-app"
squad-aca "Build the first feature and open a PR"
```

Or use GitHub Copilot as the local control plane:

```powershell
copilot --agent squad-aca
```

The Squad team runs in ACA.

## Run Codex jobs on ACA with Squad

Use this option when you want Squad to turn a GitHub issue into a pull request using OpenAI Codex CLI instead of Copilot CLI. It deploys two separate ACA jobs and leaves the Copilot deployment unchanged. Use only one dispatcher for a given issue so both runners don't pick it up.

1. **Prepare the target repository.** For a new Squad, run `squad init --client codex`; for an existing Squad, run `squad upgrade --client codex`. Review and commit the generated project files. Follow the [personal account setup](docs/codex-aca-setup.md#prepare-the-personal-accounts) to configure your GitHub PAT, Codex device login and personal Azure subscription. Never commit your user `auth.json`.
2. **Deploy from this repository.** With those credentials set in your shell, run:

   ```bash
   export RESOURCE_GROUP=rg-squad-codex LOCATION=centralus
   bash scripts/deploy-codex-aca.sh
   ```

   Azure Container Registry builds the non-root worker image with Codex, Squad and the .NET 10 SDK. You don't need local Docker.
3. **Run a session.** Apply the `squad` label to an open issue authored by the owner or a collaborator. Every 15 minutes, `caj-squad-ralph-codex` checks for work and sends issue IDs to Azure Storage Queue. KEDA starts up to three `caj-squad-session-codex` executions. Each worker uses `squad/issue-<number>` and opens a PR for review; it never merges. To request a revision, the repository owner can start an inline PR review comment with `/squad `.

To try it without waiting for cron, start the **poller**, not an empty session worker:

```bash
az containerapp job start -g "$RESOURCE_GROUP" -n caj-squad-ralph-codex
az containerapp job execution list -g "$RESOURCE_GROUP" -n caj-squad-session-codex -o table
```

An `eyes` reaction means the poller queued the work, not that the session succeeded. See the [Codex setup and operations guide](docs/codex-aca-setup.md#trigger-and-verify-a-session) to stream logs, inspect retries or verify the resulting PR.

## Assumptions and prerequisites

- **Azure**: an Azure subscription and `az` CLI signed in (`az login`), with rights to create resource groups, ACR, Container Apps, managed identities, role assignments, Log Analytics, and optional Key Vault.
- **GitHub**: `gh` CLI authenticated (`gh auth login`) and `gh auth setup-git` configured, plus a token valid for Copilot CLI headless auth. Use a separate `COPILOT_GITHUB_TOKEN` when your policy requires token separation.
- **Local tooling**: PowerShell 5.1+ or PowerShell 7 for `squad-aca` and the deploy scripts, Git, and Node.js/npm for the Squad and Copilot CLIs. `scripts/validate.ps1` needs PowerShell 7.2+ (`pwsh`); Windows PowerShell 5.1 refuses to load it. `bash` is needed only for the worker entrypoint syntax check in `scripts/validate.ps1`.
- **Telemetry**: the default OTLP sink is a standalone Aspire Dashboard running as a Container App. It uses browser-token UI auth and OTLP API-key auth. OTLP ports are internal to the ACA environment.
- **Optional .NET/Aspire path**: the `aspire/` projects require the .NET 11 SDK (pinned in `aspire/global.json`) and a .NET 11 runtime. They are opt-in and not needed for the default ACA flow. See [aspire/README.md](aspire/README.md).

Deployment writes secrets and tokens to the local, gitignored `deploy.outputs.json`. Keep it private and never commit it.

### Deploying more than once

`deploy.ps1` is safe to re-run. It reuses the resources it already created rather than making new ones, and it can be run from any directory.

### Choosing a region

The default is **Central US**. Pass `-Location` to deploy anywhere else; the resource group is named for the region it is in, so the two cannot drift apart:

```powershell
.\scripts\deploy.ps1 -SubscriptionId "<azure-subscription-id>" -Location westus3
```

Re-running with no arguments keeps the region and resource group the last deploy recorded, so changing the default never moves an existing deployment. Passing a different `-Location` moves to a resource group named for the new region rather than reusing the old one — pass `-ResourceGroupName` to choose it yourself.

If a region is out of capacity, Azure refuses with `CapacityHeavyUsage` and the deploy says so and names the command to try elsewhere. Nothing is created in a region that refuses, so switching is safe.

The container registry needs a globally unique name, so a first deploy generates one and prints it. Later runs find it again, in this order:

1. `-AcrName`, if you pass it.
2. The name recorded in `deploy.outputs.json` by the last deploy from this clone.
3. An existing registry in the resource group.

That means a **second person deploying the same environment** — a fresh clone, no `deploy.outputs.json` — picks up the registry that is already there instead of creating a second one. If several candidates exist, the deploy stops and lists them rather than guessing, because guessing wrong deploys a job against an image nobody updated.

To pin it explicitly, take the name from the first deploy's output:

```powershell
.\scripts\deploy.ps1 -SubscriptionId "<azure-subscription-id>" -AcrName "<registry-name>"
```


Useful control-plane commands:

```powershell
squad-aca doctor            # validate local repo, GitHub, Azure, ACA, and Aspire config
squad-aca sessions          # list recent ACA-hosted Squad sessions
squad-aca logs <session>    # stream logs for a session name or execution id
squad-aca stop <session>    # stop a running ACA session
squad-aca open <session>    # open the session PR when available, otherwise Aspire
squad-aca sync              # push local .squad state before dispatch
squad-aca watch status      # inspect optional watcher app
squad-aca ralph status      # inspect scheduled Ralph dispatcher
squad-aca subsquad list     # list configured SubSquads
squad-aca telemetry smoke   # emit known-good logs/traces/metrics to Aspire
```

## Existing Squad repo flow

If you already have a repo with `.squad/` initialized:

```powershell
cd path\to\existing-squad-repo
squad-aca "Use the existing Squad team to implement the next feature and open a PR"
```

Before dispatching, `squad-aca`:

1. Verifies the ACA session job exists.
2. Verifies `.squad/team.md` exists locally.
3. Commits and pushes `.squad` state plus the `squad-aca` agent file if needed.
4. Starts `caj-squad-aca-session` against the current GitHub repo and branch.

If ACA has not been deployed or configured, it stops with a deploy/configure message.

To point the command at an existing ACA deployment:

```powershell
squad-aca configure --resource-group <rg> --session-job <job> --subscription <azure-subscription-id>
```

To include all local working-tree changes, not just Squad state, add `--sync-all`.

## Direct script quick start

```powershell
.\scripts\start-session.ps1 -Repository "<github-owner>/<repo>" -Mode smoke -RunCopilotSmoke -SessionName smoke-001
.\scripts\show-status.ps1
```

Open the Aspire login URL from `deploy.outputs.json` to see traces and logs grouped by `squad-<session-name>`.

## Scale-to-zero model

| Component | Scales to zero? | Notes |
| --- | --- | --- |
| Session jobs (`caj-squad-aca-session`) | Yes | A job execution starts for a Squad session, then exits. No idle replica remains. |
| Ralph (`caj-squad-aca-ralph`) | Yes between runs | A scheduled job wakes every 5 minutes, dispatches work, then exits. |
| Watcher (`ca-squad-aca-watch`) | Yes when stopped | The optional watcher app is configured for 0/1 replicas. |
| Aspire (`ca-squad-aca-aspire`) | No, by default | Kept at 1 replica so the dashboard is available. Set it to 0 only when you will restart it before viewing telemetry. |

ACA Jobs provide per-session scale-to-zero without KEDA.

## Run a Squad session

```powershell
squad-aca "Use Squad to implement issue #123. Create a branch and PR."
```

Explicit script command:

```powershell
.\scripts\start-session.ps1 `
  -Repository "<github-owner>/<repo>" `
  -Mode prompt `
  -SessionName feature-123 `
  -Prompt "Use Squad to implement issue #123. Create a branch and PR." `
  -PushChanges `
  -OutputBranch squad/feature-123
```

Each execution schedules a new ACA job replica, sets `SQUAD_POD_ID=feature-123` and `OTEL_SERVICE_NAME=squad-feature-123`, syncs the Copilot session history to GitHub (`--sync-session=on`), and exports telemetry to Aspire.

Dispatch starts the ACA job through the ARM REST API with a JSON body built from the stored job template. Free-text values such as the prompt, session name, branch, and team stay in that body instead of appearing on any command line. `SQUAD_PROMPT` is capped at **100,000 UTF-8 bytes** on every path; the worker later appends its own publish-contract note before `copilot -p`, so the cap stays below Linux's `MAX_ARG_STRLEN` ceiling.

The worker opens its pull request against the dispatched/default branch, never a stale template value: `GITHUB_BASE_BRANCH` is a session-managed key refreshed on every execution (explicit `--branch` when given, otherwise the repository's real default branch). The agent can supply a meaningful title and body by writing `.squad-pr/title` and `.squad-pr/body.md` in the checkout before it exits — sanitized, capped, never committed, and always followed by the governance report. `squad-aca run --pr-title <title> --pr-body-file <path>` overrides those agent-supplied files from the CLI. See [docs/runbook.md](docs/runbook.md#pull-request-base-branch) for the full precedence and safety rules.

## Start without an existing repo

Use the new-project helper. It creates a GitHub repo with an initial default branch, then starts a remote Squad bootstrap session:

```powershell
squad-aca new --owner "<github-owner>" --name my-new-squad-project --description "A new app bootstrapped by Squad on ACA"
```

Direct script form:

```powershell
.\scripts\new-project.ps1 `
  -Owner "<github-owner>" `
  -Name my-new-squad-project `
  -Description "A new app bootstrapped by Squad on ACA"
```

The helper starts `SQUAD_MODE=new-project`, initializes Squad state in the ACA session, and opens a bootstrap PR from a `squad/bootstrap-*` branch.

## Ralph and watcher

The worker image contains Node.js, Azure CLI, GitHub CLI, Copilot CLI `1.0.119` (installed from the official `github/copilot-cli` release binary, `copilot-linux-x64.tar.gz`, SHA-256 pinned and verified at build time, because the approved npm feed lags behind GitHub releases), Squad `2.0.0` (installed from the official `github/squad` GitHub release bundle, `squad-linux-x64.tar.gz`, SHA-256 pinned and verified at build time; see `/opt/squad/BUNDLE-INFO.json` or `squad --version` in the image), and squad-hub `squad-hub@0.7.3` by default. This source pin takes effect only in new images built from it; existing deployments do not update automatically. Ralph is a scheduled job mode in that image. `caj-squad-aca-ralph` runs `SQUAD_MODE=ralph` every 5 minutes, polls GitHub issues, marks actionable issues as dispatched, and starts new `caj-squad-aca-session` runs.

Run a watcher:

```powershell
squad-aca status
.\scripts\start-watch.ps1 -Repository "<github-owner>/<repo>" -IntervalMinutes 5
```

Label work with **`squad-aca`**. For SubSquads, commit `.squad/streams.json` and pass `-SubSquad docs` or another stream name.

## Production secrets

Use Key Vault-backed Container Apps secrets:

```powershell
.\scripts\deploy.ps1 -UseKeyVault -KeyVaultName kv-your-squad-aca
```

## Optional .NET / Aspire integration path

`squad-aca` stays a thin ACA remote-runner and control plane. The repo also includes an optional .NET/Aspire path under [`aspire/`](aspire/):

- **Aspire** models resources as code.
- **Agent Framework** exposes the Squad session as an `AIAgent` through `Squad.Aca.Agents.MAF`.
- **ACA** remains the production execution substrate.
- **Squad** remains the orchestration system.

```powershell
cd aspire
dotnet build .\Squad.Aca.sln
cd Squad.Aca.AppHost
dotnet run   # brings up the Aspire Dashboard OTLP sink locally
```

See [aspire/README.md](aspire/README.md), [docs/architecture.md](docs/architecture.md), and [docs/maf-adapter.md](docs/maf-adapter.md).

## Validation

Run the static validation gate before pushing. It needs PowerShell 7.2+, so start it with `pwsh` (Windows PowerShell 5.1 stops at load with a version error):

```powershell
pwsh -NoProfile -File .\scripts\validate.ps1            # offline checks plus dotnet build/test when an SDK is present
pwsh -NoProfile -File .\scripts\validate.ps1 -RunDotnet # make a missing dotnet SDK a failure, not a skip
```

Run the worker suite when `bash` and `node` are available:

```bash
bash worker/tests/run-tests.sh
node --check worker/lib/parse-capabilities.js
```

The same suite runs in CI via [`.github/workflows/worker-tests.yml`](.github/workflows/worker-tests.yml). See [docs/validation.md](docs/validation.md).

If the `worker-tests` job fails, it automatically generates a concise `failure-summary.md` with
[`worker/lib/failure-summary.js`](worker/lib/failure-summary.js) (issue #144): the failing
command/step, exact failing suite/test names, the assertion context around each failure, final
status and exit code, and a pointer to the full `run-tests.out` log. The summary is appended to the
run's job summary and uploaded as the `worker-tests-failure-summary` artifact. If extraction itself
cannot find anything usable (for example, a step failed before `run-tests.out` existed), it reports
that explicitly rather than a silent or misleading result, and still points at the run URL.

## Capability-aware execution

Repositories can commit a `squad-capabilities.yml` manifest declaring the tools, credentials, services, and egress a session needs. A preflight step runs after clone and before Squad/Copilot starts. Required tools and credentials fail fast when absent. See [docs/capability-manifest.md](docs/capability-manifest.md).

The manifest also produces a deterministic routing decision: run on the default ACA job, run on an approved sandbox class, or fail closed.

## ACA Sandboxes

Azure Container Apps Sandboxes are an opt-in second execution plane that gives a session per-session isolation and default-deny egress. ACA Jobs remain the default and rollback path. The plane is off unless you enable it for a specific invocation.

Quickstart:

1. Install the standalone `aca` CLI. Sandboxes are not driven by `az`; there is no `az containerapp sandbox` command.
2. Create an identity-free sandbox group and a disk built from the pinned image of the approved class your repository will select. See [docs/runbook.md](docs/runbook.md#aca-sandboxes-preview-feature-flagged-off) for commands.
3. Add `sandboxGroup` and `sandboxDiskId` to `~/.squad-on-aca/config.json`.
4. Commit a `squad-capabilities.yml` to the repository.
5. Enable the flag and dispatch from that repository's working tree:

```powershell
$env:SQUAD_ACA_ENABLE_SANDBOX = "1"     # accepted: 1 / true / yes / on / enabled
squad-aca run "<prompt>"
```

With the flag off, a repository that needs a non-default capability is refused instead of running on the default worker. See [docs/sandboxes.md](docs/sandboxes.md).

## Triggering from a GitHub event

Label an issue **`squad-aca`**, or comment **`/squad-aca <instruction>`**, and the work runs in Azure:

```text
label an issue  ->  GitHub Actions  ->  OIDC  ->  Azure Container Apps  ->  agent  ->  branch  ->  pull request
```

| Stage | Runs on |
|---|---|
| Decide whether the event is a trigger | GitHub Actions runner |
| Federate to Azure, claim the shared lease, start the job | GitHub Actions runner |
| Route, run the agent, push the branch, open the PR | Azure Container Apps |

The workflow comments the execution name back on the issue. It does not wait for the session or poll it. See [docs/actions-trigger.md](docs/actions-trigger.md).

### Who can trigger it

Only people with access to **this repository**:

| Route | Who |
|---|---|
| Apply the `squad-aca` label | Collaborators with Triage or above |
| Comment the command | Owner, organisation member, or collaborator |
| Run the workflow manually | Collaborators with Write or above |

**To let somebody run it, add them in Settings → Collaborators and teams.** Any
role works, including Read. Removing them revokes it immediately.

`CONTRIBUTOR` is not a permission and is not accepted — GitHub reports it for
anyone who has ever had a commit merged, and on a public repository that is
anybody who once landed a pull request.

## Agent integration (Microsoft Agent Framework)

Squad on ACA is callable as an agent. `aspire/Squad.Aca.Agents.MAF` exposes the control plane as a Microsoft Agent Framework `AIAgent`.

```csharp
services.AddSingleton<ISquadAgent>(sp => new AcaSquadAgent(/* ... */));
services.AddSquadAcaAgent(o => o.DefaultRepository = "<github-owner>/<repo>");

AIAgent agent = provider.GetRequiredService<AIAgent>();
AgentResponse response = await agent.RunAsync("Fix the flaky test and open a PR.");
```

Runnable sample:

```powershell
dotnet run --project aspire/Squad.Aca.Agents.MAF.Sample -- `
  "Fix the flaky test and open a PR." --repo "<github-owner>/<repo>" --no-push
```

`RunAsync` waits for the session to finish by default. Fire-and-forget is opt-in. See [docs/maf-adapter.md](docs/maf-adapter.md) and [docs/agent-contract.md](docs/agent-contract.md).

## Operational safeguards

- Use a separate GitHub token for GitHub API work and Copilot headless auth when your policy requires separation.
- Use `-UseKeyVault` for Key Vault-backed Container Apps secrets.
- Keep `deploy.outputs.json` private; it contains deployment outputs and tokens. It is gitignored.
- Use `squad-aca sync --sync-all` only after checking the public-repo guard output. Override only for known-private repos with `SQUAD_ACA_ALLOW_UNSAFE_SYNC=1`.
- Run `scripts/validate.ps1` before pushing.

## Documentation

| If you want to | Read |
|---|---|
| Deploy it and run a session | [docs/runbook.md](docs/runbook.md) |
| Control who can start a run | [docs/security.md](docs/security.md) |
| See the security controls and how each is verified | [docs/security-report.md](docs/security-report.md) |
| Trigger sessions from GitHub issues | [docs/actions-trigger.md](docs/actions-trigger.md) |
| Declare what your repository needs | [docs/capability-manifest.md](docs/capability-manifest.md) |
| Use the second execution plane | [docs/sandboxes.md](docs/sandboxes.md) |
| Let a human approve tool calls remotely | [docs/squad-hub.md](docs/squad-hub.md) |
| Call Squad on ACA from your own code | [docs/maf-adapter.md](docs/maf-adapter.md) and [docs/agent-contract.md](docs/agent-contract.md) |
| Understand how it fits together | [docs/architecture.md](docs/architecture.md) |
| Turn something off | [docs/rollback.md](docs/rollback.md) |
| Verify a change | [docs/validation.md](docs/validation.md) |

## Relationship to Upstream Squad

Squad on ACA and [upstream Squad](https://github.com/bradygaster/squad) take different architectural approaches to production deployment:

| Aspect | squad-on-aca | Upstream (long-running app) |
|---|---|---|
| **Execution model** | One isolated **ACA Job per session** — scale-to-zero, no idle compute | Long-running **Container App** with KEDA scaling |
| **Trigger** | GitHub Actions workflow with OIDC federation (no stored secrets) | Squad Agent spawns Copilot locally or in the container |
| **Cost** | Pay only for active sessions; Jobs scale to zero between runs | Always-on app + ingress + optional KEDA autoscaling |
| **Supervision** | Optional: Squad Hub for human approval of tool calls | Optional: Squad Hub integration via hooks |

When to use **squad-on-aca**:
- You want zero idle compute and on-demand execution.
- You need GitHub Actions integration and OIDC federation.
- You want least-privilege per-session isolation.

When to use **upstream Squad container**:
- You want a long-running agent polling continuously.
- KEDA autoscaling on HTTP or queue length fits your workflow.
- Simpler operational model without per-session setup.

Both implement the same Squad agent model and team structure. To learn more about Squad fundamentals, deployment patterns, and container image configuration, see the upstream guides:

- [Azure Container Apps Scenarios](https://bradygaster.github.io/squad/docs/scenarios/azure-container-apps/) — long-running container app with KEDA
- [Container Image Reference](https://bradygaster.github.io/squad/docs/reference/container-image/) — environment variables and volume mount contract
- [Production Security Hardening](https://bradygaster.github.io/squad/docs/features/security-hardening/) — threat model, trust boundaries, and operational security

## License

MIT. See [LICENSE](LICENSE).
