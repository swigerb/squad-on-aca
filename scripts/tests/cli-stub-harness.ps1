<#
.SYNOPSIS
    Offline test harness that runs scripts/squad-aca.ps1 against stubbed `az`,
    `gh` and `squad` binaries on PATH.

.DESCRIPTION
    The CLI's observable behaviour is (a) what it prints, (b) the exit code it
    returns, and (c) the exact `az` command lines it issues. None of that can be
    asserted against a live subscription, so this harness fabricates a hermetic
    environment:

      * `az.cmd` and `gh.cmd` shims are written into a throwaway bin directory
        that is prepended to PATH. They append every invocation (one line per
        call, raw command line) to a log file and emit canned fixtures, so a
        test can assert exactly which Azure calls were made and in what order.
      * `squad.cmd` is stubbed in the same bin directory. `squad-aca doctor`
        reports whether the optional `squad` CLI is on PATH, so without a stub
        its table reads "ok" on a machine that has Squad installed and
        "optional" on one that does not -- and because `Format-Table -AutoSize`
        sizes the Status column to its widest cell, that one word re-pads every
        row of the table. Stubbing it makes the answer the same everywhere.
      * HOME / USERPROFILE are redirected to a throwaway directory holding a
        synthetic `~/.squad-on-aca/config.json`, so the developer's real
        deployment config can never influence a test run.
      * The CLI runs in a child process of the SAME PowerShell host, with
        stdout and stderr redirected to files, so the process exit code is
        observed exactly as a user's shell would see it. That child is started
        with DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 so dates and numbers render
        under the invariant culture rather than the host's locale.

    This mirrors the fake-`az`/fake-`gh`-on-PATH pattern already used by
    worker/tests/test_ralph_dispatch.sh. Nothing here touches Azure, GitHub, or
    the network.

    The fake `az` reads these environment variables, so a caller can drive the
    failure modes a live subscription would produce. Invoke-SquadCliCapture
    always resets them, so a CLI capture only ever sees default behaviour; the
    ACA-adapter checks in validate.ps1 set them directly:

      SQUAD_STUB_STOP_RC     exit code for `containerapp job stop`
      SQUAD_STUB_STOP_ERR    stderr line `containerapp job stop` emits (auth
                             failure, RBAC denial, throttling, not-found, ...)
      SQUAD_STUB_START_RC    exit code for `containerapp job start`
      SQUAD_STUB_EXEC_SEQ    marker file path; the FIRST
                             `containerapp job execution show` reports
                             Provisioning, later calls report Running
      SQUAD_STUB_EXEC_STUCK  "1" => every `execution show` reports Provisioning
      SQUAD_STUB_SBG_IDENTITY "1" => `az resource show` reports a managed
                             identity on the sandbox group (invariant 4 refusal)
      SQUAD_STUB_DRIFT       "1" => the fake `az` additionally answers the
                             LIVE read shapes scripts/lib/rbac-drift-reader
                             .ps1 (CV-1) and scripts/lib/job-drift-reader.ps1
                             (CV-2) issue, describing a DRIFTED deployment:
                             the session identity holds a resource-group
                             Contributor grant it should not and lacks its
                             job-scoped grant, and the session job inlines
                             GITHUB_TOKEN and carries an extra identity. Both
                             child checks therefore exit 1 with high-severity
                             findings, which is what makes `doctor` report
                             them as "failed" (issue #85 CV-3). Unset -- the
                             default every other capture takes -- leaves the
                             fake `az` byte-identically unchanged, so golden
                             11-doctor still pins the "unknown" path.

    The fake `aca` (Sprint 5, ACA Sandboxes provider) reads these. It records
    every invocation to SQUAD_STUB_ACA_LOG exactly like the other shims, so a
    test can assert the argv sequence and its ORDER -- which is how "egress was
    applied before the worker was launched" becomes an assertion rather than a
    hope:

      SQUAD_STUB_ACA_RC        exit code for every `aca` call (default 0)
      SQUAD_STUB_ACA_ERR       stderr line every failing `aca` call emits
      SQUAD_STUB_ACA_EGRESS_RC exit code for `sandbox egress set` only
      SQUAD_STUB_ACA_DELETE_RC exit code for `sandbox delete` only
      SQUAD_STUB_ACA_DELETE_ERR stderr for `sandbox delete` only
      SQUAD_STUB_ACA_CANCEL_RC exit code for a cancel `sandbox exec` only
      SQUAD_STUB_ACA_CANCEL_ERR stderr for a cancel `sandbox exec` only. Cancel
                               needs its own pair because its failure
                               classification (auth / RBAC / throttling /
                               transport vs "already gone") is the same
                               classification terminate makes, and it has to be
                               driven independently of the launch exec's rc.
      SQUAD_STUB_ACA_CANCEL_STATUS the `squad-cancel-status=<token>` the fake
                               sandbox reports (default `killed`). Set it to
                               `none` to reproduce issue #36 exactly: the class
                               image had no `pkill`, the chain ended in an
                               `echo`, so the exec succeeded and said only
                               `squad-cancelled` while the worker ran on.
      SQUAD_STUB_ACA_POLL_DIR  directory holding the simulated sandbox state.
                               A poll (`sandbox exec` whose command reads the
                               state dir) reports phase/exit/marker from
                               phase.txt / exit.txt / done.txt in there, so a
                               test drives a long session by editing files.
      SQUAD_STUB_ACA_TIMEOUT_ONCE marker file; the FIRST `sandbox exec` fails
                               with the real client-timeout text
                               ("Network issue - retry policy expired"), later
                               ones succeed. Proves a transport timeout is
                               treated as inconclusive and re-polled.

    Used by scripts/validate.ps1 ("ACA Job adapter", "Sandbox provider" and
    "CLI behaviour regression" sections).
#>

# Note: intentionally no Set-StrictMode / $ErrorActionPreference here. This file
# is dot-sourced into validate.ps1's scope and must not change its behaviour.

# The shims below are written as CRLF whatever this file's own line endings are;
# see scripts/tests/cmd-stub-writer.ps1.
. (Join-Path $PSScriptRoot "cmd-stub-writer.ps1")

function New-SquadCliStubEnvironment {
    <#
    .SYNOPSIS
        Creates a throwaway stub environment (bin shims, fake HOME, fixtures).

    .PARAMETER WithSandboxConfig
        Adds the ACA Sandboxes deployment keys (sandboxGroup / sandboxRegion) to
        the synthetic config. Default OFF, so the config file that backs every
        committed golden is unchanged: only the non-golden sandbox-plane checks
        in validate.ps1 ask for it.

    .OUTPUTS
        PSCustomObject with Root, BinDir, HomeDir, FixtureDir, WorkDir, AzLog
        and GhLog properties. Pass it to Invoke-SquadCliCapture and dispose of
        it with Remove-SquadCliStubEnvironment.
    #>
    param(
        [string]$Root = (Join-Path ([System.IO.Path]::GetTempPath()) ("squad-cli-stub-" + [guid]::NewGuid().ToString("N"))),
        [switch]$WithSandboxConfig
    )

    $binDir = Join-Path $Root "bin"
    $homeDir = Join-Path $Root "home"
    $fixtureDir = Join-Path $Root "fixtures"
    $workDir = Join-Path $Root "work"
    # Durable-lease ledger for this stub run. Offline and throwaway: the fake
    # `gh` backs the GitHub Contents API with this directory.
    $leaseDir = Join-Path $Root "leases"
    foreach ($dir in @($Root, $binDir, $homeDir, $fixtureDir, $workDir, $leaseDir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    New-Item -ItemType Directory -Force -Path (Join-Path $homeDir ".squad-on-aca") | Out-Null

    $azLog = Join-Path $Root "az-calls.log"
    $ghLog = Join-Path $Root "gh-calls.log"
    $squadLog = Join-Path $Root "squad-calls.log"
    $acaLog = Join-Path $Root "aca-calls.log"
    $armLog = Join-Path $Root "arm-calls.log"
    $curlLog = Join-Path $Root "curl-calls.log"
    $npxLog = Join-Path $Root "npx-calls.log"
    # Shared, ordered, cross-tool call log. `az` and the lease store both append
    # to it, so a test can assert that the lease write precedes the compute
    # request BY INDEX. It is deliberately NOT part of the golden capture: the
    # goldens cover observable CLI output, this covers ordering.
    $callLog = Join-Path $Root "dispatch-calls.log"
    Set-Content -LiteralPath $azLog -Value "" -NoNewline -Encoding ascii
    Set-Content -LiteralPath $ghLog -Value "" -NoNewline -Encoding ascii
    Set-Content -LiteralPath $armLog -Value "" -NoNewline -Encoding utf8
    Set-Content -LiteralPath $curlLog -Value "" -NoNewline -Encoding ascii
    Set-Content -LiteralPath $npxLog -Value "" -NoNewline -Encoding ascii
    Set-Content -LiteralPath $squadLog -Value "" -NoNewline -Encoding ascii
    Set-Content -LiteralPath $acaLog -Value "" -NoNewline -Encoding ascii
    Set-Content -LiteralPath $callLog -Value "" -NoNewline -Encoding ascii

    # --- Synthetic deployment config (never the developer's real one) --------
    $config = [ordered]@{
        subscriptionId = "00000000-0000-0000-0000-000000000000"
        resourceGroup  = "rg-squad-stub"
        sessionJob     = "caj-squad-aca-session"
        ralphJob       = "caj-squad-aca-ralph"
        watchApp       = "ca-squad-aca-watch"
        aspireApp      = "ca-squad-aca-aspire"
        aspireLoginUrl = "https://aspire.stub.invalid/login"
    }
    # Deliberately absent by default: a golden capture must describe a
    # deployment with no sandbox plane configured, which is what every
    # committed golden was taken against.
    if ($WithSandboxConfig) {
        $config["sandboxGroup"] = "sbg-squad-stub"
        # A private ACR image needs `--disk-id <GUID>`; `--disk` accepts public
        # images only. The provider refuses to dispatch without one, so the stub
        # deployment carries a fixed synthetic disk id.
        $config["sandboxDiskId"] = "11111111-2222-3333-4444-555555555555"
    }
    $config | ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath (Join-Path $homeDir ".squad-on-aca\config.json") -Encoding utf8

    # --- Fixtures returned by the fake `az` ---------------------------------
    Set-Content -LiteralPath (Join-Path $fixtureDir "exec-list.json") -Encoding ascii -Value @'
[
  "caj-squad-aca-session-stub01",
  "caj-squad-aca-session-stub02"
]
'@

    # startTime deliberately carries NO UTC offset. ConvertFrom-Json turns an
    # offset-bearing instant into a DateTime with Kind=Local, so `sessions`
    # would render it in the host's time zone -- 03:04 on a UTC CI runner,
    # 22:04 the previous day on a UTC-5 laptop -- and, because
    # `Format-Table -AutoSize` sizes the Started column to its widest cell, the
    # whole table would re-pad with it. An offset-free timestamp parses as
    # Kind=Unspecified, so no conversion happens and every machine renders the
    # identical wall clock. This pins the value instead of masking it: the
    # Started column is still compared character for character.
    Set-Content -LiteralPath (Join-Path $fixtureDir "exec-show.json") -Encoding ascii -Value @'
{
  "properties": {
    "status": "Running",
    "startTime": "2026-01-02T03:04:05",
    "endTime": null,
    "template": {
      "containers": [
        {
          "env": [
            { "name": "SESSION_NAME", "value": "stub-session" },
            { "name": "SQUAD_MODE", "value": "prompt" },
            { "name": "GITHUB_REPOSITORY", "value": "octo/demo" },
            { "name": "GITHUB_REF", "value": "squad/stub-session" },
            { "name": "SQUAD_DISPATCH_ROUTE", "value": "aca-job" },
            { "name": "SQUAD_DISPATCH_SOURCE", "value": "local-cli" }
          ]
        }
      ]
    }
  }
}
'@

    # Same execution, still coming up. Used to prove the ACA adapter's `wait`
    # actually polls until the execution leaves Provisioning. Same offset-free
    # startTime, for the same time-zone reason as above.
    Set-Content -LiteralPath (Join-Path $fixtureDir "exec-show-provisioning.json") -Encoding ascii -Value @'
{
  "properties": {
    "status": "Provisioning",
    "startTime": "2026-01-02T03:04:05",
    "endTime": null,
    "template": {
      "containers": [
        {
          "env": [
            { "name": "SESSION_NAME", "value": "stub-session" },
            { "name": "SQUAD_MODE", "value": "prompt" },
            { "name": "GITHUB_REPOSITORY", "value": "octo/demo" },
            { "name": "GITHUB_REF", "value": "squad/stub-session" }
          ]
        }
      ]
    }
  }
}
'@

    Set-Content -LiteralPath (Join-Path $fixtureDir "template-env.json") -Encoding ascii -Value @'
[
  { "name": "ASPIRE_OTLP_GRPC_ENDPOINT", "value": "http://ca-squad-aca-aspire:18889" },
  { "name": "OTEL_EXPORTER_OTLP_HEADERS", "secretRef": "otlp-headers" },
  { "name": "SESSION_NAME", "value": "smoke-template" }
]
'@

    Set-Content -LiteralPath (Join-Path $fixtureDir "template-container.json") -Encoding ascii -Value @'
{
  "name": "squad-worker",
  "image": "ghcr.io/example/squad-worker:stub",
  "resources": { "cpu": 1.0, "memory": "2.0Gi" }
}
'@

    Set-Content -LiteralPath (Join-Path $fixtureDir "account-show.json") -Encoding ascii -Value @'
{ "name": "Stub Subscription", "id": "00000000-0000-0000-0000-000000000000" }
'@

    # The DRIFTED session job CV-2 reads under SQUAD_STUB_DRIFT=1 (issue #85).
    # Image and every expected environment variable match intent, so the only
    # high-severity findings are the two this scenario exists to prove doctor
    # reports as a failure: GITHUB_TOKEN carries a literal value instead of a
    # secretRef, and a second, unexpected user-assigned identity is attached.
    Set-Content -LiteralPath (Join-Path $fixtureDir "drift-job-show.json") -Encoding ascii -Value @'
{"identity":{"type":"UserAssigned","userAssignedIdentities":{"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-squad-stub/providers/Microsoft.ManagedIdentity/userAssignedIdentities/uai-squad-aca-acrpull":{"principalId":"22222222-2222-2222-2222-222222222222","clientId":"33333333-3333-3333-3333-333333333333"},"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-squad-stub/providers/Microsoft.ManagedIdentity/userAssignedIdentities/uai-squad-aca-extra":{"principalId":"44444444-4444-4444-4444-444444444444","clientId":"55555555-5555-5555-5555-555555555555"}}},"properties":{"template":{"containers":[{"image":"acrsquadstub.azurecr.io/squad-worker:stub","env":[{"name":"GITHUB_REPOSITORY","value":"octo/demo"},{"name":"GITHUB_REF","value":"main"},{"name":"GITHUB_BASE_BRANCH","value":"main"},{"name":"GITHUB_TOKEN","value":"INLINED-LITERAL-NOT-A-REAL-TOKEN-0000000000"},{"name":"COPILOT_GITHUB_TOKEN","secretRef":"copilot-github-token"},{"name":"ASPIRE_OTLP_GRPC_ENDPOINT","value":"http://ca-squad-aca-aspire:18889"},{"name":"ASPIRE_OTLP_HTTP_ENDPOINT","value":"http://ca-squad-aca-aspire:18890"},{"name":"OTEL_EXPORTER_OTLP_HEADERS","secretRef":"otlp-headers"},{"name":"SQUAD_DEPLOYMENT_MODE","value":"squad-per-pod"},{"name":"ENABLE_GITHUB_REMOTE","value":"true"},{"name":"SQUAD_COPILOT_FLAGS","value":""},{"name":"SQUAD_HUB_URL","value":"https://hub.stub.invalid"},{"name":"SQUAD_HUB_TOKEN","secretRef":"squad-hub-token"},{"name":"SQUAD_HUB_APPROVAL","value":"ask"},{"name":"AZURE_SUBSCRIPTION_ID","value":"00000000-0000-0000-0000-000000000000"},{"name":"AZURE_RESOURCE_GROUP","value":"rg-squad-stub"},{"name":"AZURE_CLIENT_ID","value":"33333333-3333-3333-3333-333333333333"},{"name":"ACA_SESSION_JOB_NAME","value":"caj-squad-aca-session"}]}]}}}
'@

    # --- Fixtures returned by the fake `aca` (Sprint 5, ACA Sandboxes) -------
    # A sandbox group with NO managed identity. This is the shape the provider
    # must see before it will run anything (PRD #6 invariant 4): private-registry
    # pulls use an ACR refresh token, never an identity the sandbox could reuse.
    Set-Content -LiteralPath (Join-Path $fixtureDir "sbg-identity-none.json") -Encoding ascii -Value @'
null
'@

    # The refusal case: a group that DOES carry an identity.
    Set-Content -LiteralPath (Join-Path $fixtureDir "sbg-identity-present.json") -Encoding ascii -Value @'
{ "type": "SystemAssigned", "principalId": "11111111-1111-1111-1111-111111111111" }
'@

    # `--name` on `aca sandboxgroup disk create` becomes a LABEL, not a
    # resolvable name, so a private disk has to be addressed by GUID resolved
    # from this listing.
    Set-Content -LiteralPath (Join-Path $fixtureDir "disk-list.json") -Encoding ascii -Value @'
[
  { "id": "aaaaaaaa-1111-2222-3333-444444444444", "name": "squad-worker-stub" },
  { "id": "bbbbbbbb-5555-6666-7777-888888888888", "name": "other-disk" }
]
'@

    Set-Content -LiteralPath (Join-Path $fixtureDir "sandbox-list.json") -Encoding ascii -Value @'
[
  { "labels": { "name": "squad-stub-session" }, "status": "Running" },
  { "labels": { "name": "not-ours" }, "status": "Running" }
]
'@

    # Concurrency ceiling: two OTHER squad-owned sandboxes are already live, so a
    # class with maxConcurrentSandboxes = 2 must refuse a third.
    Set-Content -LiteralPath (Join-Path $fixtureDir "sandbox-list-busy.json") -Encoding ascii -Value @'
[
  { "labels": { "name": "squad-other-one" }, "status": "Running" },
  { "labels": { "name": "squad-other-two" }, "status": "Running" },
  { "labels": { "name": "not-ours-either" }, "status": "Running" },
  { "labels": { "name": "not-ours-again" }, "status": "Running" }
]
'@

    # Reaper fixture. The dates are absolute rather than relative on purpose:
    # a fixture whose meaning depends on when the suite runs is the class of
    # non-determinism that already broke this repository's goldens on CI once.
    #   - squad-orphan-old   far past      -> a candidate
    #   - squad-fresh-one    far future    -> never a candidate
    #   - squad-unknown-age  no timestamp  -> undecidable, never deleted
    #   - not-ours-orphan    far past      -> not ours, never touched
    Set-Content -LiteralPath (Join-Path $fixtureDir "sandbox-list-reaper.json") -Encoding ascii -Value @'
[
  { "labels": { "name": "squad-orphan-old" }, "status": "Running", "createdAt": "2020-01-02T03:04:05" },
  { "labels": { "name": "squad-fresh-one" }, "status": "Running", "createdAt": "2099-01-02T03:04:05" },
  { "labels": { "name": "squad-unknown-age" }, "status": "Running" },
  { "labels": { "name": "not-ours-orphan" }, "status": "Running", "createdAt": "2020-01-02T03:04:05" }
]
'@

    # A listing whose labels are HOSTILE. The service is not a trusted source of
    # identifiers: these are shapes New-SandboxLabelName can never produce, and
    # each one reaches an argv (`sandbox delete -l name=<label>`) or a log line.
    #   - path traversal, to address a sibling resource
    #   - an embedded newline, to forge an audit record
    Set-Content -LiteralPath (Join-Path $fixtureDir "sandbox-list-hostile-label.json") -Encoding ascii -Value @'
[
  { "labels": { "name": "squad-../../other-tenant" }, "status": "Running", "createdAt": "2020-01-02T03:04:05" }
]
'@
    Set-Content -LiteralPath (Join-Path $fixtureDir "sandbox-list-hostile-label-2.json") -Encoding ascii -Value @'
[
  { "labels": { "name": "squad-ok\nDELETED everything" }, "status": "Running", "createdAt": "2020-01-02T03:04:05" }
]
'@
    # Brokered credential creation returns an OPAQUE id; the token itself is
    # written to stdin and never appears in the response.
    Set-Content -LiteralPath (Join-Path $fixtureDir "credential-create.json") -Encoding ascii -Value @'
{ "id": "cred-stub-0001", "type": "github-copilot" }
'@

    # --- Fake `az` ----------------------------------------------------------
    # Flat goto-based dispatch (no nested parenthesised blocks) so cmd.exe
    # parsing stays predictable for arguments containing [], {} and =.
    Write-SquadCliCmdStub -LiteralPath (Join-Path $binDir "az.cmd") -Value @'
@echo off
>>"%SQUAD_STUB_AZ_LOG%" echo %*
set "A1=%~1"
set "A2=%~2"
set "A3=%~3"
set "A4=%~4"
set "Q="
set "OUT="
set "NAME="
set "SCOPE="
set "ASSIGNEE="
:sqparse
if "%~1"=="" goto sqdone
if "%~1"=="--query" set "Q=%~2"
if "%~1"=="-o" set "OUT=%~2"
if "%~1"=="--name" set "NAME=%~2"
if "%~1"=="--scope" set "SCOPE=%~2"
if "%~1"=="--assignee" set "ASSIGNEE=%~2"
shift
goto sqparse
:sqdone
if not "%A1%"=="containerapp" goto sqnotca
if not "%A2%"=="job" goto sqok
if "%A3%"=="execution" goto sqexec
if "%A3%"=="show" goto sqjobshow
if "%A3%"=="logs" goto sqjoblogs
if "%A3%"=="stop" goto sqjobstop
if "%A3%"=="start" goto sqjobstart
goto sqok
:sqexec
if "%A4%"=="list" type "%SQUAD_STUB_FIXTURES%\exec-list.json"
if "%A4%"=="show" goto sqexecshow
goto sqok
:sqexecshow
if "%SQUAD_STUB_EXEC_STUCK%"=="1" goto sqexecprov
if "%SQUAD_STUB_EXEC_SEQ%"=="" goto sqexecready
if exist "%SQUAD_STUB_EXEC_SEQ%" goto sqexecready
>"%SQUAD_STUB_EXEC_SEQ%" echo seen
goto sqexecprov
:sqexecprov
type "%SQUAD_STUB_FIXTURES%\exec-show-provisioning.json"
goto sqok
:sqexecready
type "%SQUAD_STUB_FIXTURES%\exec-show.json"
goto sqok
:sqjobshow
rem CV-1 asks for `--query id -o json` and CV-2 for the whole job `-o json`;
rem doctor's own session-job probe asks for `--query id -o tsv`. The output
rem format is what separates them, so the drift answers are keyed off it and
rem are unreachable unless SQUAD_STUB_DRIFT=1.
if "%SQUAD_STUB_DRIFT%"=="1" if "%OUT%"=="json" goto sqdriftjob
if "%Q%"=="properties.template.containers[0].env" goto sqtplenv
if "%Q%"=="properties.template.containers[0]" goto sqtplcontainer
echo /subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-squad-stub/providers/Microsoft.App/jobs/stub
goto sqok
:sqtplenv
type "%SQUAD_STUB_FIXTURES%\template-env.json"
goto sqok
:sqtplcontainer
type "%SQUAD_STUB_FIXTURES%\template-container.json"
goto sqok
:sqjoblogs
echo STUB-LOG-LINE-1
echo STUB-LOG-LINE-2
goto sqok
:sqjobstop
echo STUB-STOP-ACK
if not "%SQUAD_STUB_STOP_ERR%"=="" >&2 echo %SQUAD_STUB_STOP_ERR%
exit /b %SQUAD_STUB_STOP_RC%
:sqjobstart
if not "%SQUAD_CALL_LOG%"=="" >>"%SQUAD_CALL_LOG%" echo az job-start
echo STUB-START-ACK
exit /b %SQUAD_STUB_START_RC%
:sqnotca
if "%A1%"=="resource" goto sqresource
if "%A1%"=="identity" goto sqdriftidentity
if "%A1%"=="role" goto sqdriftrole
if "%A1%"=="acr" goto sqdriftacr
if not "%A1%"=="account" goto sqok
if not "%A2%"=="show" goto sqok
type "%SQUAD_STUB_FIXTURES%\account-show.json"
goto sqok
:sqresource
if not "%A2%"=="show" goto sqok
if "%SQUAD_STUB_SBG_IDENTITY%"=="1" type "%SQUAD_STUB_FIXTURES%\sbg-identity-present.json"
if not "%SQUAD_STUB_SBG_IDENTITY%"=="1" type "%SQUAD_STUB_FIXTURES%\sbg-identity-none.json"
exit /b %SQUAD_STUB_SBG_RC%
rem --- CV-1 / CV-2 live drift reads (issue #85) ---------------------------
rem Every label below either checks SQUAD_STUB_DRIFT itself or is only
rem reachable from a branch that already did, so with the flag unset this
rem whole section is dead code and every existing golden is unaffected.
rem The deployment described here is the stub deployment the synthetic
rem ~/.squad-on-aca/config.json already points at (rg-squad-stub, name prefix
rem squad-aca), DRIFTED in exactly the two ways issue #85 names: the session
rem identity holds a resource-group Contributor grant that is broader than
rem intent and is missing its job-scoped grant (CV-1), and the session job
rem inlines GITHUB_TOKEN and carries an extra user-assigned identity (CV-2).
:sqdriftjob
if "%Q%"=="id" goto sqdriftjobid
type "%SQUAD_STUB_FIXTURES%\drift-job-show.json"
goto sqok
:sqdriftjobid
echo "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-squad-stub/providers/Microsoft.App/jobs/caj-squad-aca-session"
goto sqok
:sqdriftidentity
if not "%SQUAD_STUB_DRIFT%"=="1" goto sqok
if "%NAME%"=="uai-squad-aca-acrpull" goto sqdriftidsession
>&2 echo ERROR: (ResourceNotFound) The Resource 'Microsoft.ManagedIdentity/userAssignedIdentities/%NAME%' was not found.
exit /b 3
:sqdriftidsession
if "%Q%"=="id" goto sqdriftidsessionid
echo {"principalId":"22222222-2222-2222-2222-222222222222","clientId":"33333333-3333-3333-3333-333333333333"}
goto sqok
:sqdriftidsessionid
echo "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-squad-stub/providers/Microsoft.ManagedIdentity/userAssignedIdentities/uai-squad-aca-acrpull"
goto sqok
:sqdriftacr
if "%A2%"=="build" goto sqacrbuild
if not "%SQUAD_STUB_DRIFT%"=="1" goto sqok
if not "%A2%"=="show" goto sqok
echo "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-squad-stub/providers/Microsoft.ContainerRegistry/registries/acrsquadstub"
goto sqok
:sqdriftrole
if not "%SQUAD_STUB_DRIFT%"=="1" goto sqok
if not "%ASSIGNEE%"=="" goto sqdriftroleassignee
if "%SCOPE%"=="/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-squad-stub/providers/Microsoft.ContainerRegistry/registries/acrsquadstub" goto sqdriftrolescoperegistry
echo []
goto sqok
:sqdriftroleassignee
echo [{"roleDefinitionName":"AcrPull","scope":"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-squad-stub/providers/Microsoft.ContainerRegistry/registries/acrsquadstub","name":"aaaaaaaa-0000-0000-0000-000000000001","principalId":"22222222-2222-2222-2222-222222222222"},{"roleDefinitionName":"Contributor","scope":"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-squad-stub","name":"aaaaaaaa-0000-0000-0000-000000000002","principalId":"22222222-2222-2222-2222-222222222222"}]
goto sqok
:sqdriftrolescoperegistry
echo [{"roleDefinitionName":"AcrPull","scope":"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-squad-stub/providers/Microsoft.ContainerRegistry/registries/acrsquadstub","name":"aaaaaaaa-0000-0000-0000-000000000001","principalId":"22222222-2222-2222-2222-222222222222"}]
goto sqok
:sqacrbuild
rem `az acr build` is a native command whose exit status the deploy must read.
rem SQUAD_STUB_ACR_BUILD_RC makes it fail the way a real remote build does.
if "%SQUAD_STUB_ACR_BUILD_RC%"=="" goto sqok
if "%SQUAD_STUB_ACR_BUILD_RC%"=="0" goto sqok
>&2 echo ERROR: stub acr build failed
exit /b %SQUAD_STUB_ACR_BUILD_RC%
:sqok
exit /b 0
'@

    # --- Fake `gh` ----------------------------------------------------------
    # `api` is answered here as well as by fake-gh.js: the lease store spawns
    # `gh` through SQUAD_GH_BIN, but `doctor` calls `gh` straight off PATH to
    # check whether the ACTIVE identity can WRITE to the repository (issue #22).
    # SQUAD_STUB_GH_PUSH / SQUAD_STUB_GH_LOGIN / SQUAD_STUB_GH_API_RC let a test
    # drive the read-only-account case and the probe-failed case without a
    # second harness.
    Write-SquadCliCmdStub -LiteralPath (Join-Path $binDir "gh.cmd") -Value @'
@echo off
>>"%SQUAD_STUB_GH_LOG%" echo %*
if "%~1"=="repo" goto ghrepo
if "%~1"=="pr" goto ghpr
if "%~1"=="api" goto ghapi
if "%~1"=="auth" goto ghauth
exit /b 0
:ghrepo
echo octo/demo
exit /b 0
:ghpr
echo []
exit /b 0
:ghauth
if not "%~2"=="token" exit /b 0
if "%SQUAD_STUB_GH_AUTH_TOKEN%"=="" exit /b 1
echo %SQUAD_STUB_GH_AUTH_TOKEN%
exit /b 0
:ghapi
if not "%SQUAD_STUB_GH_API_RC%"=="" if not "%SQUAD_STUB_GH_API_RC%"=="0" exit /b %SQUAD_STUB_GH_API_RC%
if "%~2"=="user" goto ghuser
if "%SQUAD_STUB_GH_PUSH%"=="false" goto ghnopush
echo {"admin":true,"pull":true,"push":true}
exit /b 0
:ghnopush
echo {"admin":false,"pull":true,"push":false}
exit /b 0
:ghuser
if "%SQUAD_STUB_GH_LOGIN%"=="" echo octo-stub
if not "%SQUAD_STUB_GH_LOGIN%"=="" echo %SQUAD_STUB_GH_LOGIN%
exit /b 0
'@

    # --- Fake `squad` -------------------------------------------------------
    # `squad` is OPTIONAL for squad-aca (only `init` uses it, with an npx
    # fallback), so whether it is installed is a property of the developer's
    # machine, not of the CLI. `doctor` reports that as ok / optional. Stubbing
    # it makes the answer "installed" on every machine, which is what keeps the
    # doctor golden portable. It logs like the other shims, so if any command
    # ever starts shelling out to it that becomes a visible capture diff rather
    # than a silent behaviour change.
    Write-SquadCliCmdStub -LiteralPath (Join-Path $binDir "squad.cmd") -Value @'
@echo off
>>"%SQUAD_STUB_SQUAD_LOG%" echo %*
if "%~1"=="health" if "%~2"=="--json" goto sqhealth
echo STUB-SQUAD-ACK
if "%SQUAD_STUB_SQUAD_RC%"=="" exit /b 0
exit /b %SQUAD_STUB_SQUAD_RC%
:sqhealth
echo {"schema":"squad-health/v1","status":"pass","checks":[{"id":"team","status":"pass","message":"stub team state is present"},{"id":"registry-charters","status":"pass","message":"stub registry charters are readable"},{"id":"routing","status":"pass","message":"stub routing is readable"},{"id":"state-backend","status":"pass","message":"stub state backend is local"},{"id":"env-vars","status":"pass","message":"stub environment is ready"}]}
exit /b 0
'@

    # --- Fake `npx` ---------------------------------------------------------
    # The no-`squad` fallback for init/upgrade/export/import is
    # `npx -y @bradygaster/squad-cli@latest <verb>`. Stubbing it keeps those
    # paths offline (no package traffic) and lets a test choose its exit code.
    Write-SquadCliCmdStub -LiteralPath (Join-Path $binDir "npx.cmd") -Value @'
@echo off
>>"%SQUAD_STUB_NPX_LOG%" echo %*
echo STUB-NPX-ACK
if "%SQUAD_STUB_NPX_RC%"=="" exit /b 0
exit /b %SQUAD_STUB_NPX_RC%
'@

    # --- Fake `curl` (issue #90 finding 3, doctor's Aspire URL reachability) -
    # Test-AcaAspireReachability (scripts/lib/aca-logs.ps1) shells out to
    # `curl` exactly like every az/gh call goes through Invoke-CliSafe -- one
    # external binary is the whole test seam. Stubbing it here means a golden
    # capture never depends on whether "aspire.stub.invalid" (an RFC 2606
    # reserved, guaranteed-unresolvable name) can actually be looked up by
    # whatever DNS resolver the test happens to run behind.
    #
    # SQUAD_STUB_CURL_RC selects curl's own exit code: 0 = reachable (every
    # golden capture's default), 6 = COULDNT_RESOLVE_HOST (dead DNS), 28 =
    # OPERATION_TIMEDOUT (slow/unreachable). Any value is accepted so a test
    # can reproduce curl's full, real classification space without touching
    # a network.
    Write-SquadCliCmdStub -LiteralPath (Join-Path $binDir "curl.cmd") -Value @'
@echo off
if not "%SQUAD_STUB_CURL_LOG%"=="" (>>"%SQUAD_STUB_CURL_LOG%" echo %*)
exit /b %SQUAD_STUB_CURL_RC%
'@

    # --- Fake `aca` (Sprint 5, ACA Sandboxes) -------------------------------
    # ACA Sandboxes are driven by a standalone `aca` binary, not by an `az`
    # extension, so this is a separate shim with its own log. The log is what
    # turns "egress is applied before any repository code runs" into an
    # assertion: a test reads the recorded argv sequence and compares INDEXES.
    #
    # Same flat goto dispatch as the fake `az`, for the same reason -- the
    # `-c` argument carries a whole shell command full of &, > and | and must
    # arrive intact. Delayed expansion is switched on only where the command
    # text has to be inspected.
    #
    # Sprint 7 added STDIN handling. `set /p` reads one line from standard
    # input, which is exactly how the real `aca` accepts a token that must not
    # appear on a command line. Recording what arrived on stdin to a file is
    # what turns "the credential is delivered out of band" into a behavioural
    # assertion: the test can prove BOTH that the token never appeared in the
    # recorded argv AND that the full value still reached the process.
    Write-SquadCliCmdStub -LiteralPath (Join-Path $binDir "aca.cmd") -Value @'
@echo off
>>"%SQUAD_STUB_ACA_LOG%" echo %*
set "A1=%~1"
set "A2=%~2"
set "A3=%~3"
set "CMD="
set "FSFILE="
:acaparse
if "%~1"=="" goto acaparsed
if "%~1"=="-c" set "CMD=%~2"
if "%~1"=="--file" set "FSFILE=%~2"
shift
goto acaparse
:acaparsed
if "%A1%"=="sandboxgroup" goto acasbg
if not "%A1%"=="sandbox" goto acaok
if "%A2%"=="create" goto acacreate
if "%A2%"=="egress" goto acaegress
if "%A2%"=="lifecycle" goto acalifecycle
if "%A2%"=="exec" goto acaexec
if "%A2%"=="fs" goto acafs
if "%A2%"=="list" goto acalist
if "%A2%"=="delete" goto acadelete
goto acaok
:acafs
rem `aca sandbox fs write` uploads a LOCAL FILE. The stub copies its content to
rem SQUAD_STUB_ACA_SEED_STDIN so a test can assert exactly what the sandbox
rem would have received -- including one line per credential plane.
if not "%A3%"=="write" goto acaok
if "%SQUAD_STUB_ACA_SEED_STDIN%"=="" goto acafsdone
if "%FSFILE%"=="" goto acafsdone
if not exist "%FSFILE%" goto acafsdone
copy /y "%FSFILE%" "%SQUAD_STUB_ACA_SEED_STDIN%" >nul
:acafsdone
echo Uploaded.
exit /b %SQUAD_STUB_ACA_SEED_RC%
:acasbg
if "%A2%"=="credential" goto acacred
if not "%A2%"=="disk" goto acaok
if not "%A3%"=="list" goto acaok
type "%SQUAD_STUB_FIXTURES%\disk-list.json"
exit /b %SQUAD_STUB_ACA_RC%
:acacred
if "%A3%"=="delete" goto acacreddel
if not "%A3%"=="create" goto acaok
set "TOK="
set /p TOK=
if not "%SQUAD_STUB_ACA_CRED_STDIN%"=="" >"%SQUAD_STUB_ACA_CRED_STDIN%" echo %TOK%
if not "%SQUAD_STUB_ACA_CRED_ERR%"=="" >&2 echo %SQUAD_STUB_ACA_CRED_ERR%
if not "%SQUAD_STUB_ACA_CRED_RC%"=="0" exit /b %SQUAD_STUB_ACA_CRED_RC%
if "%SQUAD_STUB_ACA_CRED_ID%"=="" goto acacredfixture
echo {"id": "%SQUAD_STUB_ACA_CRED_ID%"}
exit /b 0
:acacredfixture
type "%SQUAD_STUB_FIXTURES%\credential-create.json"
exit /b 0
:acacreddel
if not "%SQUAD_STUB_ACA_CREDDEL_ERR%"=="" >&2 echo %SQUAD_STUB_ACA_CREDDEL_ERR%
exit /b %SQUAD_STUB_ACA_CREDDEL_RC%
:acacreate
echo STUB-SANDBOX-CREATED
if not "%SQUAD_STUB_ACA_ERR%"=="" >&2 echo %SQUAD_STUB_ACA_ERR%
exit /b %SQUAD_STUB_ACA_RC%
:acaegress
if not "%SQUAD_STUB_ACA_EGRESS_ERR%"=="" >&2 echo %SQUAD_STUB_ACA_EGRESS_ERR%
exit /b %SQUAD_STUB_ACA_EGRESS_RC%
:acalifecycle
exit /b %SQUAD_STUB_ACA_RC%
:acalist
if "%SQUAD_STUB_ACA_LIST_RC%"=="" set "SQUAD_STUB_ACA_LIST_RC=%SQUAD_STUB_ACA_RC%"
if not "%SQUAD_STUB_ACA_LIST_ERR%"=="" >&2 echo %SQUAD_STUB_ACA_LIST_ERR%
if "%SQUAD_STUB_ACA_LIST_FIXTURE%"=="" goto acalistdefault
type "%SQUAD_STUB_FIXTURES%\%SQUAD_STUB_ACA_LIST_FIXTURE%"
exit /b %SQUAD_STUB_ACA_LIST_RC%
:acalistdefault
type "%SQUAD_STUB_FIXTURES%\sandbox-list.json"
exit /b %SQUAD_STUB_ACA_LIST_RC%
:acadelete
if not "%SQUAD_STUB_ACA_DELETE_ERR%"=="" >&2 echo %SQUAD_STUB_ACA_DELETE_ERR%
exit /b %SQUAD_STUB_ACA_DELETE_RC%
:acaexec
if "%SQUAD_STUB_ACA_TIMEOUT_ONCE%"=="" goto acaexec2
if exist "%SQUAD_STUB_ACA_TIMEOUT_ONCE%" goto acaexec2
>"%SQUAD_STUB_ACA_TIMEOUT_ONCE%" echo seen
>&2 echo Error: Network issue - retry policy expired
exit /b 1
:acaexec2
setlocal enabledelayedexpansion
if not "!CMD:squad-credentials-vault=!"=="!CMD!" goto acavault
if not "!CMD:squad-credential-refreshed=!"=="!CMD!" goto acarefresh
if not "!CMD:squad-launched=!"=="!CMD!" goto acalaunch
if not "!CMD:squad-cancelled=!"=="!CMD!" goto acacancel
if not "!CMD:echo marker=!"=="!CMD!" goto acapoll
if not "!CMD:tail -n=!"=="!CMD!" goto acalogs
endlocal
goto acaok
:acavault
endlocal
rem The real vault exec reports the mode it achieved; the provider refuses to
rem upload into anything but 700, so the stub must report a real value.
echo squad-credentials-vault-%SQUAD_STUB_ACA_VAULT_MODE%
exit /b %SQUAD_STUB_ACA_SEED_RC%
:acarefresh
endlocal
rem The MID-SESSION credential refresh (issue #32). Like the vault exec, the
rem real command reports the mode it ACHIEVED rather than what it attempted, and
rem the provider refuses anything that is not 600 -- a wider mode discloses the
rem token for the rest of the session, and `missing` means the upload never
rem landed and the worker is still holding the OLD token. The stub must
rem therefore be able to report a wrong answer, not only a right one.
echo squad-credential-refreshed-%SQUAD_STUB_ACA_REFRESH_MODE%
exit /b %SQUAD_STUB_ACA_REFRESH_RC%
:acalaunch
endlocal
echo squad-launched
exit /b %SQUAD_STUB_ACA_EXEC_RC%
:acacancel
endlocal
if not "%SQUAD_STUB_ACA_CANCEL_ERR%"=="" >&2 echo %SQUAD_STUB_ACA_CANCEL_ERR%
rem A non-zero rc is a TRANSPORT failure: the remote script never ran, so there
rem is no verdict to report and the provider must fall back to its classifier.
if not "%SQUAD_STUB_ACA_CANCEL_RC%"=="0" exit /b %SQUAD_STUB_ACA_CANCEL_RC%
rem `none` reproduces issue #36 exactly -- the pinned image had no `pkill`, the
rem chain ended in an `echo`, so the exec succeeded and said only
rem `squad-cancelled` while the worker kept running and kept billing.
if "%SQUAD_STUB_ACA_CANCEL_STATUS%"=="none" goto acacancelquiet
if "%SQUAD_STUB_ACA_CANCEL_STATUS%"=="killed" goto acacancelok
if "%SQUAD_STUB_ACA_CANCEL_STATUS%"=="already-dead" goto acacancelok
if "%SQUAD_STUB_ACA_CANCEL_STATUS%"=="already-terminal" goto acacancelok
rem Every other token is a REPORTED FAILURE, and the stub deliberately exits 0
rem for it: the provider must believe the sandbox's verdict, not the exec's own
rem status. That is the whole correction issue #36 asks for.
echo squad-cancel-status=%SQUAD_STUB_ACA_CANCEL_STATUS%
exit /b 0
:acacancelok
echo squad-cancelled
echo squad-cancel-status=%SQUAD_STUB_ACA_CANCEL_STATUS%
exit /b 0
:acacancelquiet
echo squad-cancelled
exit /b 0
:acalogs
endlocal
if exist "%SQUAD_STUB_ACA_POLL_DIR%\session-log.txt" type "%SQUAD_STUB_ACA_POLL_DIR%\session-log.txt"
exit /b %SQUAD_STUB_ACA_EXEC_RC%
:acapoll
endlocal
set "P=unknown"
set "E=none"
set "M=absent"
if exist "%SQUAD_STUB_ACA_POLL_DIR%\phase.txt" set /p P=<"%SQUAD_STUB_ACA_POLL_DIR%\phase.txt"
if exist "%SQUAD_STUB_ACA_POLL_DIR%\exit.txt" set /p E=<"%SQUAD_STUB_ACA_POLL_DIR%\exit.txt"
if exist "%SQUAD_STUB_ACA_POLL_DIR%\done.txt" set "M=done"
echo phase=%P%
echo exit=%E%
echo marker=%M%
exit /b %SQUAD_STUB_ACA_EXEC_RC%
:acaok
exit /b 0
'@

    return [pscustomobject]@{
        Root       = $Root
        BinDir     = $binDir
        HomeDir    = $homeDir
        FixtureDir = $fixtureDir
        WorkDir    = $workDir
        AzLog      = $azLog
        GhLog      = $ghLog
        SquadLog   = $squadLog
        AcaLog     = $acaLog
        ArmLog     = $armLog
        CurlLog    = $curlLog
        NpxLog     = $npxLog
        LeaseDir   = $leaseDir
        CallLog    = $callLog
        FakeGhPath = (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) "worker\tests\lib\fake-gh.js")
    }
}

function Initialize-SquadCliStubRepository {
    <#
    .SYNOPSIS
        Turns the stub work directory into a real git repo with a local bare
        origin and a minimal .squad/ state tree.

    .DESCRIPTION
        `squad-aca run` refuses to dispatch without .squad/team.md and syncs
        Squad state (add / commit / push) before starting the execution. Both
        are real git operations, so covering `run` needs a real repository --
        just not a remote one. The "origin" here is a bare repo inside the same
        throwaway directory, so the push is local and offline.
    #>
    param([Parameter(Mandatory = $true)][object]$Stub)

    $origin = Join-Path $Stub.Root "origin.git"
    git init --quiet --bare $origin 2>&1 | Out-Null

    Push-Location $Stub.WorkDir
    try {
        git init --quiet --initial-branch=main 2>&1 | Out-Null
        git config user.email "stub@example.invalid" | Out-Null
        git config user.name "Squad Stub" | Out-Null
        git config commit.gpgsign false | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $Stub.WorkDir ".squad") | Out-Null
        Set-Content -LiteralPath (Join-Path $Stub.WorkDir ".squad\team.md") -Value "# Stub team" -Encoding utf8
        Set-Content -LiteralPath (Join-Path $Stub.WorkDir "README.md") -Value "# stub" -Encoding utf8
        git add -A 2>&1 | Out-Null
        git commit --quiet -m "stub baseline" 2>&1 | Out-Null
        git remote add origin $origin 2>&1 | Out-Null
        git push --quiet -u origin main 2>&1 | Out-Null
    } finally {
        Pop-Location
    }
    return $origin
}

function New-SquadCliDriftDeployment {
    <#
    .SYNOPSIS
        Mirrors the scripts/ tree under test into the throwaway stub root and
        drops a synthetic deploy.outputs.json beside it, so `squad-aca doctor`
        can drive the REAL CV-1/CV-2 drift child scripts (issue #85 CV-3).

    .DESCRIPTION
        Both drift entrypoints resolve intent from the repo root's
        deploy.outputs.json, and `doctor` deliberately does not pass a path
        override -- it invokes them exactly as an operator would. Writing that
        file into the developer's own checkout to test it would be both
        destructive and non-hermetic, so the scripts/ tree is mirrored into
        the stub root instead and the synthetic deployment config is written
        as ITS repo root. Nothing outside the throwaway stub directory is
        touched, and the mirror is deleted with the rest of the stub.

        The values match the deployment the fake `az` answers for under
        SQUAD_STUB_DRIFT=1 and the synthetic ~/.squad-on-aca/config.json:
        resource group rg-squad-stub, name prefix squad-aca (so the session
        identity is uai-squad-aca-acrpull and the session job is
        caj-squad-aca-session), registry acrsquadstub.

        scripts/tests is deliberately NOT mirrored: `doctor` never reads it,
        and copying it would double the cost of every drift capture.

    .OUTPUTS
        The path of squad-aca.ps1 inside the mirrored tree.
    #>
    param(
        [Parameter(Mandatory = $true)][object]$Stub,
        [Parameter(Mandatory = $true)][string]$ScriptsRoot
    )

    $repoRoot = Join-Path $Stub.Root "repo"
    $scriptsCopy = Join-Path $repoRoot "scripts"
    New-Item -ItemType Directory -Force -Path $scriptsCopy | Out-Null
    Get-ChildItem -LiteralPath $ScriptsRoot -File | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination $scriptsCopy -Force
    }
    Get-ChildItem -LiteralPath $ScriptsRoot -Directory | Where-Object { $_.Name -ne "tests" } | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination $scriptsCopy -Recurse -Force
    }

    [ordered]@{
        subscriptionId = "00000000-0000-0000-0000-000000000000"
        resourceGroup  = "rg-squad-stub"
        pullIdentity   = "uai-squad-aca-acrpull"
        acrName        = "acrsquadstub"
        workerImage    = "acrsquadstub.azurecr.io/squad-worker:stub"
        sessionJob     = "caj-squad-aca-session"
    } | ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath (Join-Path $repoRoot "deploy.outputs.json") -Encoding utf8

    return (Join-Path $scriptsCopy "squad-aca.ps1")
}

function New-SquadCliScriptMirror {
    <#
    .SYNOPSIS
        Mirrors the scripts/ tree under test into the throwaway stub root.

    .DESCRIPTION
        `squad-aca.ps1` resolves its repo root from its own location and reads
        deploy.outputs.json there when present. Golden captures must never
        depend on a developer's ignored local deployment record, so ordinary
        captures run from this clean mirror. Drift captures use
        New-SquadCliDriftDeployment instead because they intentionally add a
        synthetic deploy.outputs.json beside the mirrored scripts.
    #>
    param(
        [Parameter(Mandatory = $true)][object]$Stub,
        [Parameter(Mandatory = $true)][string]$ScriptsRoot
    )

    $repoRoot = Join-Path $Stub.Root "repo-clean"
    $scriptsCopy = Join-Path $repoRoot "scripts"
    New-Item -ItemType Directory -Force -Path $scriptsCopy | Out-Null
    Get-ChildItem -LiteralPath $ScriptsRoot -File | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination $scriptsCopy -Force
    }
    Get-ChildItem -LiteralPath $ScriptsRoot -Directory | Where-Object { $_.Name -ne "tests" } | ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination $scriptsCopy -Recurse -Force
    }
    $sourceRepoRoot = Split-Path -Parent $ScriptsRoot
    $sourceWorkerLib = Join-Path $sourceRepoRoot "worker\lib"
    if (Test-Path -LiteralPath $sourceWorkerLib) {
        $workerLibCopy = Join-Path $repoRoot "worker\lib"
        New-Item -ItemType Directory -Force -Path $workerLibCopy | Out-Null
        Copy-Item -Path (Join-Path $sourceWorkerLib "*") -Destination $workerLibCopy -Recurse -Force
    }
    $sourceConfig = Join-Path $sourceRepoRoot "config"
    if (Test-Path -LiteralPath $sourceConfig) {
        Copy-Item -LiteralPath $sourceConfig -Destination (Join-Path $repoRoot "config") -Recurse -Force
    }

    return (Join-Path $scriptsCopy "squad-aca.ps1")
}

function Reset-SquadCliStubLog {
    <#
    .SYNOPSIS
        Truncates the recorded az/gh/squad/aca invocation logs between cases.
    #>
    param([Parameter(Mandatory = $true)][object]$Stub)
    Set-Content -LiteralPath $Stub.AzLog -Value "" -NoNewline -Encoding ascii
    Set-Content -LiteralPath $Stub.GhLog -Value "" -NoNewline -Encoding ascii
    if ($Stub.ArmLog) { Set-Content -LiteralPath $Stub.ArmLog -Value "" -NoNewline -Encoding utf8 }
    if ($Stub.SquadLog) { Set-Content -LiteralPath $Stub.SquadLog -Value "" -NoNewline -Encoding ascii }
    if ($Stub.AcaLog) { Set-Content -LiteralPath $Stub.AcaLog -Value "" -NoNewline -Encoding ascii }
    if ($Stub.CurlLog) { Set-Content -LiteralPath $Stub.CurlLog -Value "" -NoNewline -Encoding ascii }
    if ($Stub.NpxLog) { Set-Content -LiteralPath $Stub.NpxLog -Value "" -NoNewline -Encoding ascii }
}

function Get-SquadCliStubCall {
    <#
    .SYNOPSIS
        Returns the recorded command lines for the fake az (default), gh, squad
        or aca.

    .DESCRIPTION
        The `aca` log is ordered, and that order is the point: a caller can
        assert that the egress call was recorded BEFORE the exec that launched
        the worker, which is the only way to test "policy is applied before any
        repository code runs" rather than merely "policy is applied".
    #>
    param(
        [Parameter(Mandatory = $true)][object]$Stub,
        [ValidateSet("az", "gh", "squad", "aca", "arm", "curl", "npx")][string]$Tool = "az"
    )
    $path = switch ($Tool) {
        "gh"    { $Stub.GhLog }
        "squad" { $Stub.SquadLog }
        "aca"   { $Stub.AcaLog }
        "arm"   { $Stub.ArmLog }
        "curl"  { $Stub.CurlLog }
        "npx"   { $Stub.NpxLog }
        default { $Stub.AzLog }
    }
    if (-not $path -or -not (Test-Path $path)) { return @() }
    $raw = Get-Content -LiteralPath $path -Raw
    if (-not $raw) { return @() }
    return @(($raw -split "`r?`n") | Where-Object { $_ -ne "" } | ForEach-Object { $_.Trim() })
}

function Invoke-SquadCliCapture {
    <#
    .SYNOPSIS
        Runs squad-aca.ps1 in a child process under the stub environment and
        captures stdout, stderr, and the real process exit code.

    .PARAMETER ScriptPath
        Full path to the squad-aca.ps1 under test. Parameterised so the same
        harness can drive a baseline copy of the script for differential
        comparison against another revision.

    .PARAMETER StopExitCode
        Exit code the fake `az containerapp job stop` returns. Used to prove the
        CLI propagates an Azure failure instead of swallowing it.

    .PARAMETER GhPush
        What the fake `gh api repos/<owner>/<name> --jq .permissions` reports for
        `push`. "false" drives the issue #22 case: an identity that can read the
        repository but not write to it.

    .PARAMETER GhApiExitCode
        Exit code the fake `gh api` returns. Non-zero drives the probe-failed
        fallback, where a diagnostic must not replace the real error.

    .PARAMETER SandboxFlag
        Value for SQUAD_ACA_ENABLE_SANDBOX. Defaults to "" (OFF), which is the
        golden-portability pin: every capture that backs a committed golden takes
        the default, so "flag off is byte-identical" stays a property the golden
        gate tests rather than an accident of the developer's shell. Only the
        non-golden sandbox-plane checks in validate.ps1 pass "1"; a validate.ps1
        assertion proves scripts/tests/cli-capture-cases.ps1 never does.

    .PARAMETER GhFailMode / GhFailPath / GhPermissions / GhLogin
        Passed through to worker/tests/lib/fake-gh.js, which backs the lease
        store. Same knobs the bash suite uses, so both languages are driven
        against one implementation of GitHub's semantics.

    .PARAMETER GitToken / CopilotToken / GhAuthToken
        The credential environment a sandbox-routed dispatch resolves from.
        Pinned by the harness for the same reason the `gh` identity is: whether
        a developer happens to have GH_TOKEN exported must not decide whether a
        capture dispatches or refuses. -GitToken defaults to a fixed stub value
        so the sandbox-plane checks have a usable credential; -CopilotToken
        defaults to empty (the reuse-with-a-warning path, which is what a real
        `gh auth login` machine has); -GhAuthToken defaults to empty so the
        fake `gh auth token` FAILS unless a test explicitly drives that fallback.

    .PARAMETER CredentialFileCapture
        Path the fake `aca sandbox fs write` copies the uploaded credential file
        to, so a test can assert exactly what the sandbox would have received.
        Empty (the default) discards it, which is what every golden capture does.

    .PARAMETER DriftMode
        "1" turns on the fake `az`'s CV-1/CV-2 live drift answers (issue #85),
        so `doctor` drives the real drift child scripts against a deployment
        that IS drifted and must report both rows as "failed". Defaults to ""
        -- every other capture, golden 11-doctor included, is pinned to the
        unchanged fake `az` and still records the "unknown" rows.

    .PARAMETER CurlExitCode
        The fake `curl`'s exit code (issue #90 finding 3): 0 = reachable
        (every golden capture's default, so "Aspire URL ok <url>" stays
        byte-identical to before this feature existed), 6 = dead DNS, 28 =
        timeout. See Test-AcaAspireReachability in scripts/lib/aca-logs.ps1.
    #>
    param(
        [Parameter(Mandatory = $true)][object]$Stub,
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [string[]]$CliArguments = @(),
        [int]$StopExitCode = 0,
        [int]$StartExitCode = 0,
        [string]$GhPush = "true",
        [string]$GhLogin = "octo-stub",
        [int]$GhApiExitCode = 0,
        [string]$GhFailMode = "",
        [string]$GhFailPath = "",
        [string]$GhPermissions = "",
        [string]$SandboxFlag = "",
        [string]$GitToken = "ghs-stub-git-token-value",
        [string]$CopilotToken = "",
        [string]$GhAuthToken = "",
        [string]$CredentialFileCapture = "",
        [string]$DriftMode = "",
        [int]$CurlExitCode = 0,
        [int]$SquadExitCode = 0,
        [int]$NpxExitCode = 0,
        [int]$AcrBuildExitCode = 0,
        [switch]$HideInstalledSquad,
        [string]$ForbiddenAzArgValue = "",
        [switch]$FailOnAzPercentToken
    )

    $hostExe = (Get-Process -Id $PID).Path
    $outFile = Join-Path $Stub.Root ("out-" + [guid]::NewGuid().ToString("N") + ".txt")
    $errFile = Join-Path $Stub.Root ("err-" + [guid]::NewGuid().ToString("N") + ".txt")

    $envNames = @("PATH", "HOME", "HOMEDRIVE", "HOMEPATH", "USERPROFILE",
                  "DOTNET_SYSTEM_GLOBALIZATION_INVARIANT",
                  "SQUAD_STUB_AZ_LOG",
                  "SQUAD_STUB_GH_LOG", "SQUAD_STUB_SQUAD_LOG",
                  "SQUAD_STUB_ACA_LOG", "SQUAD_STUB_ARM_LOG", "SQUAD_STUB_ARM_MALFORMED",
                  "SQUAD_STUB_CURL_LOG", "SQUAD_STUB_CURL_RC",
                  "SQUAD_STUB_SQUAD_RC", "SQUAD_STUB_NPX_LOG", "SQUAD_STUB_NPX_RC", "SQUAD_STUB_ACR_BUILD_RC",
                  "SQUAD_STUB_FIXTURES",
                  "SQUAD_STUB_STOP_RC", "SQUAD_STUB_START_RC",
                  "SQUAD_STUB_STOP_ERR", "SQUAD_STUB_EXEC_SEQ", "SQUAD_STUB_EXEC_STUCK",
                  "SQUAD_STUB_SBG_IDENTITY", "SQUAD_STUB_SBG_RC", "SQUAD_STUB_DRIFT",
                  "SQUAD_STUB_ACA_RC", "SQUAD_STUB_ACA_ERR",
                  "SQUAD_STUB_ACA_EXEC_RC", "SQUAD_STUB_ACA_EGRESS_RC", "SQUAD_STUB_ACA_EGRESS_ERR",
                  "SQUAD_STUB_ACA_DELETE_RC", "SQUAD_STUB_ACA_DELETE_ERR",
                  "SQUAD_STUB_ACA_CANCEL_RC", "SQUAD_STUB_ACA_CANCEL_ERR", "SQUAD_STUB_ACA_CANCEL_STATUS",
                  "SQUAD_STUB_ACA_POLL_DIR", "SQUAD_STUB_ACA_TIMEOUT_ONCE",
                  "SQUAD_STUB_ACA_SEED_RC", "SQUAD_STUB_ACA_SEED_STDIN", "SQUAD_STUB_ACA_VAULT_MODE",
                  "SQUAD_STUB_ACA_REFRESH_MODE", "SQUAD_STUB_ACA_REFRESH_RC",
                  "SQUAD_STUB_ACA_CRED_RC", "SQUAD_STUB_ACA_CRED_ERR", "SQUAD_STUB_ACA_CRED_ID",
                  "SQUAD_STUB_ACA_CRED_STDIN", "SQUAD_STUB_ACA_CREDDEL_RC", "SQUAD_STUB_ACA_CREDDEL_ERR",
                  "SQUAD_ACA_ENABLE_SANDBOX", "SQUAD_ACA_SANDBOX_CLI",
                  "SQUAD_STUB_GH_PUSH", "SQUAD_STUB_GH_LOGIN", "SQUAD_STUB_GH_API_RC",
                  "SQUAD_STUB_GH_AUTH_TOKEN",
                  "SQUAD_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN",
                  "SQUAD_COPILOT_GITHUB_TOKEN", "COPILOT_GITHUB_TOKEN",
                  "SQUAD_GH_BIN", "FAKE_GH_STATE", "FAKE_GH_FAIL_MODE", "FAKE_GH_FAIL_PATH",
                  "FAKE_GH_PERMISSIONS", "FAKE_GH_LOGIN", "SQUAD_CALL_LOG",
                  "SQUAD_LEASE_NOW", "SQUAD_LEASE_TTL_SECONDS", "SQUAD_LEASE_BRANCH")
    $saved = @{}
    foreach ($name in $envNames) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name, "Process")
    }

    $exitCode = $null
    try {
        $env:PATH = "$($Stub.BinDir);$($env:PATH)"
        if ($HideInstalledSquad) {
            # Drop every PATH directory that holds a real `squad` so the script
            # takes its npx fallback on a machine that has squad installed. The
            # stub bin is kept; a test removes its squad.cmd.
            $stubBin = $Stub.BinDir.TrimEnd('\')
            $squadDirs = @(Get-Command squad -All -ErrorAction SilentlyContinue |
                ForEach-Object { Split-Path -Parent $_.Source } |
                Where-Object { $_.TrimEnd('\') -ne $stubBin })
            if ($squadDirs.Count -gt 0) {
                $keep = @($env:PATH -split [System.IO.Path]::PathSeparator | Where-Object {
                    $entry = $_.TrimEnd('\')
                    $entry -eq $stubBin -or -not ($squadDirs | Where-Object { $_.TrimEnd('\') -eq $entry })
                })
                $env:PATH = $keep -join [System.IO.Path]::PathSeparator
            }
        }
        # Cover every way a PowerShell host derives $HOME (5.1 uses
        # HOMEDRIVE+HOMEPATH; 7 prefers HOME, then USERPROFILE).
        $root = [System.IO.Path]::GetPathRoot($Stub.HomeDir).TrimEnd('\')
        $env:HOME = $Stub.HomeDir
        $env:USERPROFILE = $Stub.HomeDir
        $env:HOMEDRIVE = $root
        $env:HOMEPATH = $Stub.HomeDir.Substring($root.Length)
        $env:SQUAD_STUB_AZ_LOG = $Stub.AzLog
        $env:SQUAD_STUB_GH_LOG = $Stub.GhLog
        $env:SQUAD_STUB_SQUAD_LOG = $Stub.SquadLog
        $env:SQUAD_STUB_CURL_LOG = $Stub.CurlLog
        $env:SQUAD_STUB_CURL_RC = "$CurlExitCode"
        $env:SQUAD_STUB_SQUAD_RC = "$SquadExitCode"
        $env:SQUAD_STUB_NPX_LOG = $Stub.NpxLog
        $env:SQUAD_STUB_NPX_RC = "$NpxExitCode"
        $env:SQUAD_STUB_ACR_BUILD_RC = "$AcrBuildExitCode"
        $env:SQUAD_STUB_FIXTURES = $Stub.FixtureDir
        # Dates and numbers otherwise render under the host's locale, so a
        # capture taken on an en-US box would not match one taken on a de-DE
        # box. .NET honours this switch on every platform, including Windows,
        # where there is no per-process time-zone or culture override.
        $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = "1"
        $env:SQUAD_STUB_STOP_RC = "$StopExitCode"
        $env:SQUAD_STUB_START_RC = "$StartExitCode"
        $env:SQUAD_STUB_ARM_LOG = $Stub.ArmLog
        $env:SQUAD_STUB_ARM_MALFORMED = "0"
        # The adapter-level checks in validate.ps1 drive these; a CLI capture
        # must always see the default (quiet, sequence-free) stub behaviour.
        $env:SQUAD_STUB_STOP_ERR = ""
        $env:SQUAD_STUB_EXEC_SEQ = ""
        $env:SQUAD_STUB_EXEC_STUCK = ""
        $env:SQUAD_STUB_SBG_IDENTITY = ""
        $env:SQUAD_STUB_SBG_RC = "0"
        # Pinned like every other stub knob: only a case that explicitly asks
        # for the drifted deployment sees the CV-1/CV-2 live answers.
        $env:SQUAD_STUB_DRIFT = $DriftMode
        # The `aca` shim is on PATH for every capture so that any command which
        # ever starts shelling out to it shows up as a capture diff -- and the
        # captures RECORD its calls in an `### ACA CALLS` section, which is what
        # makes that claim true rather than aspirational. It must be quiet and
        # default-configured, exactly like the `az` shim.
        $env:SQUAD_STUB_ACA_LOG = $Stub.AcaLog
        $env:SQUAD_STUB_ACA_RC = "0"
        $env:SQUAD_STUB_ACA_ERR = ""
        $env:SQUAD_STUB_ACA_EXEC_RC = "0"
        $env:SQUAD_STUB_ACA_EGRESS_RC = "0"
        $env:SQUAD_STUB_ACA_EGRESS_ERR = ""
        $env:SQUAD_STUB_ACA_DELETE_RC = "0"
        $env:SQUAD_STUB_ACA_DELETE_ERR = ""
        $env:SQUAD_STUB_ACA_CANCEL_RC = "0"
        $env:SQUAD_STUB_ACA_CANCEL_ERR = ""
        $env:SQUAD_STUB_ACA_CANCEL_STATUS = "killed"
        $env:SQUAD_STUB_ACA_POLL_DIR = ""
        $env:SQUAD_STUB_ACA_TIMEOUT_ONCE = ""
        $env:SQUAD_STUB_ACA_SEED_RC = "0"
        # An UNSET stub knob is not a default -- cmd expands it to the literal
        # `%NAME%`, which is never "0", so the fake `aca` takes its failure
        # branch and returns nothing. Every knob the fake reads must be pinned.
        $env:SQUAD_STUB_ACA_CRED_RC = "0"
        $env:SQUAD_STUB_ACA_CRED_ERR = ""
        $env:SQUAD_STUB_ACA_CRED_ID = ""
        $env:SQUAD_STUB_ACA_CRED_STDIN = ""
        $env:SQUAD_STUB_ACA_CREDDEL_RC = "0"
        $env:SQUAD_STUB_ACA_CREDDEL_ERR = ""
        # The provider REFUSES to upload a credential into a state directory that
        # is not 0700, so the stub reports a real mode. A test that needs the
        # refusal sets this to something else after the capture environment is
        # built.
        if (-not $env:SQUAD_STUB_ACA_VAULT_MODE) { $env:SQUAD_STUB_ACA_VAULT_MODE = "700" }
        # Same rule for the mid-session refresh exec (issue #32): an unset knob
        # expands to the literal `%NAME%` under cmd, which is neither 600 nor a
        # number, so the refusal path would fire for the wrong reason.
        if (-not $env:SQUAD_STUB_ACA_REFRESH_MODE) { $env:SQUAD_STUB_ACA_REFRESH_MODE = "600" }
        if (-not $env:SQUAD_STUB_ACA_REFRESH_RC) { $env:SQUAD_STUB_ACA_REFRESH_RC = "0" }
        $env:SQUAD_STUB_ACA_SEED_STDIN = $CredentialFileCapture
        # THE golden-portability pin for Sprint 5. A CLI capture must always be
        # taken with the sandbox feature flag OFF, whatever the developer's shell
        # happens to have exported -- that is what makes "flag off is
        # byte-identical to main" a property the golden gate actually tests
        # rather than an accident of the machine it ran on. -SandboxFlag defaults
        # to "" so every golden capture is still pinned OFF; only the non-golden
        # sandbox-plane checks in validate.ps1 turn it on.
        $env:SQUAD_ACA_ENABLE_SANDBOX = $SandboxFlag
        $env:SQUAD_ACA_SANDBOX_CLI = ""
        # --- Dispatch leases (Sprint 6) -------------------------------------
        # Every dispatch now writes a durable lease through `gh` before compute
        # is requested. The lease store spawns `gh` itself, so it is pointed at
        # the SAME offline fake the worker suite uses -- one implementation of
        # GitHub's semantics for both languages. The clock and TTL are pinned so
        # a capture can never depend on how long the run took, and the ledger is
        # a throwaway directory inside the stub root.
        $env:SQUAD_GH_BIN = $Stub.FakeGhPath
        $env:FAKE_GH_STATE = $Stub.LeaseDir
        $env:FAKE_GH_FAIL_MODE = $GhFailMode
        $env:FAKE_GH_FAIL_PATH = $GhFailPath
        $env:FAKE_GH_PERMISSIONS = $GhPermissions
        $env:FAKE_GH_LOGIN = $GhLogin
        # `doctor` asks `gh` on PATH whether the ACTIVE identity can write here
        # (issue #22). Pinned so the answer is a property of the stub, not of the
        # developer's GitHub account, which is what keeps the doctor golden
        # portable.
        $env:SQUAD_STUB_GH_PUSH = $GhPush
        $env:SQUAD_STUB_GH_LOGIN = $GhLogin
        $env:SQUAD_STUB_GH_API_RC = "$GhApiExitCode"
        # The sandbox plane resolves its credentials from this environment
        # (scripts/squad-aca.ps1, Resolve-SessionSandboxCredential). Pinning
        # every source keeps a capture a property of the stub: an exported
        # GH_TOKEN on the developer's box can neither rescue a refusal test nor
        # break a dispatch test.
        $env:SQUAD_GITHUB_TOKEN = ""
        $env:GH_TOKEN = $GitToken
        $env:GITHUB_TOKEN = ""
        $env:SQUAD_COPILOT_GITHUB_TOKEN = $CopilotToken
        $env:COPILOT_GITHUB_TOKEN = ""
        $env:SQUAD_STUB_GH_AUTH_TOKEN = $GhAuthToken
        $env:SQUAD_CALL_LOG = $Stub.CallLog
        $env:SQUAD_LEASE_NOW = "2024-05-01T00:00:00.000Z"
        $env:SQUAD_LEASE_TTL_SECONDS = "3600"
        $env:SQUAD_LEASE_BRANCH = "squad-aca-leases"

        $argList = @("-NoProfile", "-NonInteractive", "-File", $ScriptPath) + $CliArguments
        if ($IsWindows) {
            # Start-Process joins an array with spaces and does not escape
            # embedded quotes, so the child would see a hostile prompt with its
            # quotes stripped. Hand it one command line built with the Windows
            # argv rules instead, so the CLI receives each argument byte-exact.
            $argList = ($argList | ForEach-Object { ConvertTo-SquadCliWindowsArgument $_ }) -join " "
        }
        $proc = Start-Process -FilePath $hostExe -ArgumentList $argList `
            -WorkingDirectory $Stub.WorkDir -NoNewWindow -Wait -PassThru `
            -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        $exitCode = $proc.ExitCode
    } finally {
        foreach ($name in $envNames) {
            [Environment]::SetEnvironmentVariable($name, $saved[$name], "Process")
        }
    }

    $stdout = ""
    $stderr = ""
    if (Test-Path $outFile) { $stdout = [System.IO.File]::ReadAllText($outFile) }
    if (Test-Path $errFile) { $stderr = [System.IO.File]::ReadAllText($errFile) }
    Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue

    # Argv-leak check for the Windows az.cmd shim. It runs here, in PowerShell,
    # over the argv log that az.cmd already writes, because expanding a hostile
    # value inside az.cmd itself makes cmd.exe parse its quotes and & | < > as
    # syntax. Any distinctive word of the forbidden value, or any % token, on an
    # az argv line means free text crossed the Windows command line.
    $azCalls = @(Get-SquadCliStubCall -Stub $Stub -Tool az)
    if ($ForbiddenAzArgValue) {
        $markers = @($ForbiddenAzArgValue -split '\s+' | Where-Object { $_ -cmatch '^[A-Za-z_]{5,}$' })
        foreach ($line in $azCalls) {
            foreach ($marker in $markers) {
                if ($line.Contains($marker)) {
                    $stderr += "`nSTUB-ARGV-LEAK: forbidden free-text value reached az.cmd"
                    break
                }
            }
        }
    }
    if ($FailOnAzPercentToken -and @($azCalls | Where-Object { $_.Contains('%') }).Count -gt 0) {
        $stderr += "`nSTUB-ARGV-LEAK: percent token reached az.cmd"
    }

    return [pscustomobject]@{
        ExitCode   = $exitCode
        StdOut     = $stdout
        StdErr     = $stderr
        AzCalls    = $azCalls
        GhCalls    = @(Get-SquadCliStubCall -Stub $Stub -Tool gh)
        ArmCalls   = @(Get-SquadCliStubCall -Stub $Stub -Tool arm)
        SquadCalls = @(Get-SquadCliStubCall -Stub $Stub -Tool squad)
        AcaCalls   = @(Get-SquadCliStubCall -Stub $Stub -Tool aca)
        CurlCalls  = @(Get-SquadCliStubCall -Stub $Stub -Tool curl)
        NpxCalls   = @(Get-SquadCliStubCall -Stub $Stub -Tool npx)
    }
}

function ConvertTo-SquadCliWindowsArgument {
    # Quotes one argument per the CommandLineToArgvW rules: backslashes are
    # literal unless they precede a quote, where they are doubled.
    param([AllowEmptyString()][string]$Value)
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $sb = [System.Text.StringBuilder]::new('"')
    $backslashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq [char]'\') {
            $backslashes++
        } elseif ($ch -eq [char]'"') {
            [void]$sb.Append('\', 2 * $backslashes + 1).Append('"')
            $backslashes = 0
        } else {
            if ($backslashes -gt 0) { [void]$sb.Append('\', $backslashes) }
            [void]$sb.Append($ch)
            $backslashes = 0
        }
    }
    if ($backslashes -gt 0) { [void]$sb.Append('\', 2 * $backslashes) }
    return $sb.Append('"').ToString()
}

function Remove-SquadCliStubEnvironment {
    param([Parameter(Mandatory = $true)][object]$Stub)
    if ($Stub -and $Stub.Root -and (Test-Path $Stub.Root)) {
        Remove-Item -LiteralPath $Stub.Root -Recurse -Force -ErrorAction SilentlyContinue
    }
}
