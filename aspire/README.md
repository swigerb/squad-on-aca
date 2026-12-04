# Optional .NET / Aspire integration path

This directory is an **optional** integration path for Squad on ACA. It is
**not** required to deploy or run Squad on Azure Container Apps, and it does
**not** replace the ACA Jobs control plane in [`../scripts`](../scripts) and
[`../worker`](../worker).

## Why this exists

The primary architecture keeps `squad-aca` as a thin ACA remote-runner / control
plane. These projects add a separate, opt-in path that layers cleanly on top:

| Layer | Responsibility | Where |
| --- | --- | --- |
| **Aspire** | Models resources (the Aspire Dashboard OTLP sink + the `squad-worker` container) as code | `Squad.Aca.AppHost` |
| **Agent contract** | Dispatches a Squad session from .NET over `squad-aca --json` | `Squad.Aca.Agents` (net11.0, zero package references) |
| **Agent Framework** | Exposes that contract as a MAF `AIAgent` | `Squad.Aca.Agents.MAF` (the only `Microsoft.Agents.AI` reference) |
| **ACA** | Remains the production execution substrate | `../scripts/deploy.ps1` |
| **Squad** | Remains the orchestration system inside the worker | `../worker` |

Use it to run a local, telemetry-wired smoke of the worker against a real Aspire
Dashboard before dispatching work to ACA.

## Layout

```
aspire/
  global.json                  # pins the .NET 11 SDK (11.0.100, no prerelease)
  Directory.Build.props        # NuGet audit gate: advisories are build errors
  Squad.Aca.sln
  Squad.Aca.AppHost/
    Squad.Aca.AppHost.csproj   # Aspire AppHost project
    AppHost.cs                 # models the dashboard + optional worker container
    appsettings.json           # non-secret defaults
    appsettings.Development.json  # gitignored; put local overrides/tokens here
  Squad.Aca.Agents/            # net11.0, ZERO package references
    AgentAbstraction.cs        # ISquadAgent + its records (the contract)
    AcaSquadAgent.cs           # ISquadAgent over `squad-aca --json`
    ISquadCliInvoker.cs        # the fakeable process seam
    SquadCliProcessInvoker.cs  # the real `pwsh -File squad-aca.ps1` runner
    SquadCliLocator.cs         # entry-point discovery, no hardcoded paths
    SquadAgentOptions.cs
    SquadAgentExceptions.cs
    SecretRedactor.cs
  Squad.Aca.Agents.Tests/      # xunit.v3, fully offline
  Squad.Aca.Agents.MAF/        # net11.0, the ONLY Microsoft.Agents.AI reference
    SquadAcaAIAgent.cs         # AIAgent over ISquadAgent (dispatch, poll, stop)
    SquadAcaAgentOptions.cs    # long-run mode, timeout, backoff, stop budget
    SquadAcaAgentRunOptions.cs # per-run overrides (AgentRunOptions subclass)
    SquadAcaAgentSession.cs    # AgentSession carrying the last handle
    SquadBackgroundResponse.cs # the only MEAI001 suppression in the repo
    SquadContinuationToken.cs  # squad-aca/continuation@1, schema-checked
    ISquadPollingClock.cs      # the seam that tests a 90-minute timeout in ms
    SquadAcaAgentServiceCollectionExtensions.cs  # AddSquadAcaAgent()
  Squad.Aca.Agents.MAF.Tests/  # xunit.v3, fully offline
  Squad.Aca.Agents.MAF.Sample/ # runnable MAF host; the live end-to-end evidence
    Program.cs                 # resolves the base AIAgent from DI and calls it
    SampleOptions.cs           # prompt/repo/mode from arguments or environment
```

## `Squad.Aca.Agents` — the agent contract

`ISquadAgent` is what a Microsoft Agent Framework `AIAgent` wraps:

```
MAF pipeline
  └─ AIAgent                (Squad.Aca.Agents.MAF, the only Microsoft.Agents.AI reference)
       └─ ISquadAgent       (this library, net11.0, zero package references)
            └─ squad-aca --json  ->  ACA Job | ACA Sandbox
```

Three properties are deliberate and enforced:

- **Zero package references.** `scripts/validate.ps1` fails the build if a
  `<PackageReference>` appears in `Squad.Aca.Agents.csproj`. A restore failure
  in the Agent Framework adapter must not be able to take the contract — and
  everything that depends on it — down with it.
- **`net11.0`, like every project here.** All six projects target `net11.0` and
  `global.json` pins the 11.0 SDK, so the contract, the adapter, the sample, the
  tests and the AppHost can reference one another with no seam where one end
  must lag the other. The contract still has no package references, so its
  target framework drags no dependency with it.
- **`--json`, not output parsing.** `AcaSquadAgent` talks to the control plane
  through `squad-aca run|status|sessions --json`. The human-readable output is
  pinned byte-for-byte by 22 golden captures whose purpose is to catch
  *unintended* UX changes; making it load-bearing for a machine contract would
  turn every deliberate wording change into a breaking API change. See
  [`../docs/agent-contract.md`](../docs/agent-contract.md).

There is deliberately **no poll-to-completion** operation *here*. Squad sessions
run 10–60 minutes and MAF's `RunAsync` is request/response; reconciling those is
an adapter decision, and it is made in `Squad.Aca.Agents.MAF` below.
`RunSessionAsync` returns an opaque handle, and `GetSessionStatusAsync` /
`CancelSessionAsync` address that handle.

A **fail-closed** route throws `SquadRouteFailedClosedException` with the
resolver's reason preserved. A repository whose required capabilities cannot be
met must never look like a dispatch that worked.

## `Squad.Aca.Agents.MAF` — the Agent Framework adapter

A separate project, holding the **only** `Microsoft.Agents.AI` reference in the
repository. A caller that wants the contract without the framework references one
project; a caller that wants an `AIAgent` references two.

```csharp
services.AddSingleton<ISquadAgent>(sp => new AcaSquadAgent(/* ... */));
services.AddSquadAcaAgent(o => o.DefaultRepository = "octo/example");
```

`AddSquadAcaAgent()` registers `SquadAcaAIAgent` and the base `AIAgent` as the
**same** instance; `AddKeyedSquadAcaAgent(key, ...)` does the keyed equivalent.

The long-run answer, in one line: **`RunToCompletion` is the default** — a MAF
caller that did not ask for a background response is promised a finished answer,
and in a workflow that text feeds the next node, so a receipt there is not a
smaller answer but a wrong one. `DispatchOnly` is available via
`AgentRunOptions.AllowBackgroundResponses` or `SquadAcaAgentRunOptions.LongRunMode`.
Cancellation and timeout both **stop** the ACA session — on a fresh token, since
the caller's is already dead — rather than orphaning it.

Full rationale, the pinned version, the polling schedule and the MEAI001 finding:
[`../docs/maf-adapter.md`](../docs/maf-adapter.md).

## Package references

The AppHost is a plain `Microsoft.NET.Sdk` project (the `Aspire.AppHost.Sdk` is
obsolete in Aspire 17, diagnostic `ASPIRE012`) and pins:

- `Aspire.Hosting.AppHost` `17.0.1`
- the standalone dashboard image `mcr.microsoft.com/aspire/dashboard:17.0.0`
  (`Squad:AspireDashboardTag`), the same tag `scripts/deploy.ps1` deploys. MCR
  publishes no `17.0.1` dashboard image; `scripts/validate.ps1` requires only
  that the dashboard's major version match `Aspire.Hosting.AppHost`.

The Microsoft **Agent Framework** package `Microsoft.Agents.AI` is pinned at an
exact **`1.28.0`** in `Squad.Aca.Agents.MAF` and referenced **nowhere else**. It
has since reached GA, but the quarantine stays: a stable package is not a frozen
one, part of the surface the adapter uses is still `[Experimental]`, and the cost
of the separation is one `.csproj`. Do not add the package to
`Squad.Aca.Agents`, which `scripts/validate.ps1` enforces along with the exact
pin, the one-way dependency, and solution membership.

`aspire/Directory.Build.props` makes NuGet vulnerability advisories (direct and
transitive) build errors; `scripts/validate.ps1` also runs
`dotnet list package --vulnerable` and `--deprecated` with `--include-transitive`.

## Prerequisites

- The **.NET 11 SDK** (`11.0.100`, pinned by `aspire/global.json`; `dotnet --list-sdks`).
  An older SDK cannot build this solution; `validate.ps1` reports that as a SKIP,
  or a failure under `-RunDotnet`.
- .NET 11 runtime present (`dotnet --list-runtimes`).
- A container runtime (Docker/Podman) if you want Aspire to actually start the
  dashboard/worker containers. Building the solution does not require one.
- Network access to `nuget.org` for the first restore.

## Build

```powershell
cd aspire
dotnet build .\Squad.Aca.sln
dotnet test --solution .\Squad.Aca.sln
```

`aspire/global.json` opts `dotnet test` into Microsoft.Testing.Platform mode for
the xunit.v3 test projects, so pass the solution with `--solution`.

The tests are fully offline: every one fakes `ISquadCliInvoker`, so none of them
starts PowerShell, contacts Azure, or opens a socket. `scripts/validate.ps1` runs
both commands automatically whenever a dotnet SDK is on PATH.

If restore fails in a locked-down environment, the projects still parse and
review as source; the static structure checks in `scripts/validate.ps1` continue
to run. See [`../docs/validation.md`](../docs/validation.md) for guidance.

## Run (local telemetry smoke)

```powershell
cd aspire\Squad.Aca.AppHost
dotnet run
```

This starts the standalone Aspire Dashboard (the default OTLP sink) with:

- UI auth = **BrowserToken** (never `Unsecured`)
- OTLP auth = **ApiKey** (never `Unsecured`)
- ACA deployment keeps OTLP ports (18889/18890) **internal-only**. This local
  AppHost exposes OTLP endpoints for developer smoke testing.

To also start the `squad-worker` container wired to the dashboard, set
`Squad:RunWorker=true` and provide a repository:

```powershell
$env:Squad__RunWorker = "true"
$env:Squad__GitHubRepository = "<github-owner>/<repo>"
dotnet run
```

## Security

- No secrets are committed. The browser token and OTLP API key are read from
  configuration/user-secrets/environment at run time and generated when absent.
- Put local tokens only in `appsettings.Development.json` (gitignored) or use
  `dotnet user-secrets`.
- The AppHost mirrors the OTLP auth posture of `scripts/deploy.ps1`; do not
  weaken it to `Unsecured`.
