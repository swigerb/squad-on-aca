# Run Squad with Codex on Azure Container Apps Jobs

Use this path for a **trusted personal repository**. It creates two jobs and a private worker image alongside, not in place of, the Copilot deployment. Do not point both pollers or a `squad-dispatch.yml` workflow at the same issues: their dispatch receipts are independent.

| Job | Trigger | Per execution |
| --- | --- | --- |
| `caj-squad-ralph-codex` | UTC cron, `*/15 * * * *` by default | 1 vCPU, 2 GiB, 30 minutes, one retry |
| `caj-squad-session-codex` | KEDA `azure-queue`, one visible message per execution, 30-second polling, 0–3 executions | 2 vCPUs, 4 GiB, one hour, one replica; queue handles retries |

## Prepare the personal accounts

1. Use a personal machine or an isolated personal Linux shell, a personal Azure subscription and tenant, and a personal GitHub repository. For OpenAI inference you also need a ChatGPT plan that includes Codex; for Azure inference use a model deployment instead. Do not use a corporate checkout, Git credential store, OneDrive folder, or shared home directory. Install Bash, Azure CLI with Bicep and the `containerapp` extension, `gh`, `jq`, Squad and Codex. No local Docker daemon is required.
2. In the **target repository**, run `squad init --client codex` (or `squad upgrade --client codex` for an existing Squad). Review and commit the resulting `.squad/`, `AGENTS.md` and `.codex/` project files. Never commit a **user** `.codex/auth.json`. Protect the default branch and require PR review. Only enable trusted repository code, MCP servers, collaborators and CI: this worker executes code, and its credentials and managed identity are not isolated from other processes of the same user.
3. Create a fine-grained personal GitHub PAT scoped to **only that repository**, with metadata read and contents, issues and pull requests read/write. Do not grant administration or workflows write. The jobs reject a PAT whose login differs from `REPO_OWNER`.
4. Sign in with dedicated profiles. On Linux, keep these outside both repositories and synced folders:

   ```bash
   umask 077
   export AZURE_CONFIG_DIR="$HOME/.azure-squad-personal"
   export GH_CONFIG_DIR="$HOME/.config/gh-squad-personal"
   export CODEX_HOME="$HOME/.codex-squad-personal"
   mkdir -p "$AZURE_CONFIG_DIR" "$GH_CONFIG_DIR" "$CODEX_HOME"
   export AZURE_TENANT_ID='<personal-tenant-uuid>' AZURE_SUBSCRIPTION_ID='<personal-subscription-uuid>'
   az login --tenant "$AZURE_TENANT_ID" --use-device-code
   az account set --subscription "$AZURE_SUBSCRIPTION_ID"
   az account show --query '{login:user.name,tenant:tenantId,subscription:id}' -o table
   export REPO_OWNER='<personal-github-login>' REPO_NAME='<target-repo>'
   read -rsp 'Personal repo PAT: ' GH_TOKEN; echo; export GH_TOKEN
   gh api --hostname github.com user --jq .login
   ```

   **OpenAI only:** enable device-code login in your personal ChatGPT security settings if needed. Codex normally writes `~/.codex/auth.json`; the isolated `CODEX_HOME` above changes that location. If your CLI uses an OS keyring, set `cli_auth_credentials_store = "file"` in the personal `config.toml` **before** logging in. Base64 is not encryption. Do not echo the value, run with `set -x`, or paste it into command history.

   ```bash
   codex login --device-auth
   export CODEX_AUTH_JSON_B64="$(base64 < "$CODEX_HOME/auth.json" | tr -d '\r\n')"
   ```

### Use an Azure model deployment

For Azure inference, skip the device login and OAuth export. Set these values **before deploying**. The worker uses your Azure `/openai/v1` Responses endpoint; it neither needs a ChatGPT subscription nor falls back across providers during a task.

```bash
export CODEX_FALLBACK_PROVIDER=azure
export AZURE_OPENAI_ENDPOINT='https://<resource>.openai.azure.com'  # or https://<resource>.services.ai.azure.com
export AZURE_OPENAI_DEPLOYMENT='<responses-compatible-deployment-name>'
read -rsp 'Azure inference key: ' AZURE_OPENAI_API_KEY; echo; export AZURE_OPENAI_API_KEY
```

## Build and deploy

Run these commands from the **squad-on-aca checkout** in the same Linux shell. The deployer needs resource creation and role assignment rights, ACR Tasks build and manifest read access. Register `Microsoft.App`, `Microsoft.ContainerRegistry`, `Microsoft.Storage`, `Microsoft.ManagedIdentity`, `Microsoft.Insights` and `Microsoft.OperationalInsights` first if your personal subscription has not used them. Set a budget: inactive sessions cost no execution time, but ACR, logs, storage, scheduled polling and optional model inference can still incur charges.

```bash
export RESOURCE_GROUP=rg-squad-codex LOCATION=centralus
# Optional: export CRON_EXPRESSION='0 * * * *' DOTNET_CHANNEL=10.0
bash scripts/deploy-codex-aca.sh
unset GH_TOKEN CODEX_AUTH_JSON_B64 AZURE_OPENAI_API_KEY
```

The script provisions the Consumption environment, Log Analytics, Application Insights and queue-scoped RBAC; runs `az acr build` on an allowlisted context; then deploys the jobs pinned to the **image digest**. Basic ACR uses ARM-audience tokens and `AcrPull` for each job identity; no ACR admin or storage account keys. Console/system logs go to Log Analytics. The environment also routes application-emitted OTLP logs/traces to Application Insights; it does not record model prompts or automatically instrument CLI activity.

ACA job secrets hold the PAT and **only** the chosen inference credential. The OpenAI session creates a private `~/.codex/auth.json` (`0600`); the Azure session uses its inference key instead. Both run `codex --ask-for-approval never exec --sandbox workspace-write --ephemeral -`: the session reads the prompt from stdin, does not wait for interactive approvals, and does not grant unrestricted filesystem access. A refreshed OAuth token in a replica is **not** written back. Sharing one rotating refresh token across replicas can require re-login; max three is a concurrency cap, not a rate-limit guarantee. For OAuth expiry or `401`, repeat device login and redeploy the fresh secret.

Do not compile `jobs.bicepparam` to disk with live credentials. The deploy script passes the parameter source directly to Azure CLI; its secret inputs are secure ARM parameters.

## Trigger and verify a session

1. In the personal target repo, create a small owner/collaborator-authored issue (for example, change one line of documentation). Apply the `squad` label. Leave the issue open and labeled while working on its PR.
2. Wait for cron, or trigger **the poller** once. An `eyes` reaction from the personal owner means “enqueued,” not “succeeded.” KEDA starts the worker; the worker rechecks GitHub eligibility, clones into `/workspace`, runs Codex and pushes `squad/issue-<number>`. It creates a PR, never merges. Post an **inline PR review comment** beginning `/squad ` as the personal owner on that same-repo branch to request another session. Fork PRs and arbitrary commenters cannot select a checkout.

   ```bash
   az containerapp job start -g "$RESOURCE_GROUP" -n caj-squad-ralph-codex
   for job in caj-squad-ralph-codex caj-squad-session-codex; do
     az containerapp job execution list -g "$RESOURCE_GROUP" -n "$job" -o table
   done
   # Stream while the session replica is running:
   job=caj-squad-session-codex
   execution=$(az containerapp job execution list -g "$RESOURCE_GROUP" -n "$job" --query 'sort_by(@,&properties.startTime)[-1].name' -o tsv)
   replica=$(az containerapp job replica list -g "$RESOURCE_GROUP" -n "$job" --execution "$execution" --query '[0].name' -o tsv)
   az containerapp job logs show -g "$RESOURCE_GROUP" -n "$job" --execution "$execution" \
     --replica "$replica" --container worker --follow
   ```

   For finished replicas, open the `log-squad-codex` workspace and search `ContainerAppConsoleLogs_CL` and `ContainerAppSystemLogs_CL` for the execution name. Check the resulting PR diff and CI, not just an execution's exit status. If the Codex workspace sandbox cannot run under your ACA kernel, stop: do not bypass it or enable privileged execution.

3. For a webhook producer, use the same queue instead of starting a job or passing GitHub event bodies as prompts. Grant its identity **Storage Queue Data Message Sender** on `squad-sessions` only. Authenticate/verify GitHub webhook signatures, repository identity and event eligibility in the producer. Send plain JSON with positive numeric IDs: `{"issue":42}` or `{"issue":42,"pr":51,"comment":123456}` (the **inline review comment ID**, not a review ID). KEDA observes depth; it does not inject the payload. For a smoke test with a sender-authorized identity:

   ```bash
   storage=$(az deployment group show -g "$RESOURCE_GROUP" -n codex-foundation --query properties.outputs.storageAccount.value -o tsv)
   az storage message put --auth-mode login --account-name "$storage" -q squad-sessions --content '{"issue":42}' -o none
   ```

Queue delivery is **at least once**. The worker claims one message for 65 minutes (longer than the job timeout), deletes it only after success or an intentional stale-item skip, and never force-pushes. A commit trailer lets retries finish a missing PR without rerunning the model. Overlapping deliveries can consume model time before one push wins. After three failed deliveries the next claim moves the envelope to `squad-sessions-poison`. Inspect it with `az storage message peek` under a separate authorized operator identity. Fix the failure, then re-enqueue the envelope; do not remove the poison copy until you verify success. Do not add an owner `eyes` reaction manually unless you intend to suppress polling.

To remove the deployment, confirm the personal subscription and that the group contains only these resources, then run `az group delete -n "$RESOURCE_GROUP" --subscription "$AZURE_SUBSCRIPTION_ID"`.

Related: [Copilot deployment and runbook](runbook.md) · [KEDA queue scaler](https://keda.sh/docs/latest/scalers/azure-storage-queue/) · [Codex on Azure](https://learn.microsoft.com/azure/foundry/openai/how-to/codex).
