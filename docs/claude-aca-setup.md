# Run Claude Code with Squad on ACA

Use this runner to take a trusted GitHub issue through a Claude Code session and open a PR. The `squad-claude` image contains the pinned native Claude Code CLI, Squad, GitHub CLI, Azure CLI and .NET 10 SDK. It runs as UID 1000. A scheduled Ralph job checks GitHub every 15 minutes; KEDA starts a session only when its queue has work, with at most one concurrent Claude execution.

## Prepare the repository and accounts

1. In the **target repository**, run `squad init --client claude` or `squad upgrade --client claude`. Review and commit the generated `.claude/agents/squad.md`, `CLAUDE.md`, `.squad/` and other project files. Do not commit personal credentials. The runner selects the `squad` agent and loads only the image's `squad state-mcp` server. Protect the default branch and require PR review.
2. Use a trusted, personally owned GitHub repo and a dedicated fine-grained PAT belonging to its owner. Grant metadata read and contents, issues and pull requests read/write **only on that repo**, not workflow or admin access. Use a personal Azure subscription and tenant. Do not use corporate code, accounts or shared credential directories for a personal deployment. The container and tool policy are not a security boundary between processes running as the same user.
3. From the **squad-on-aca checkout**, use Linux Bash with `az`, Bicep, the `containerapp` extension, `gh` and `jq`. The deployer needs permission to create resources, build in ACR and assign Azure roles. Before your first deployment, register `Microsoft.App`, `Microsoft.ContainerRegistry`, `Microsoft.ManagedIdentity`, `Microsoft.Storage`, `Microsoft.Insights` and `Microsoft.OperationalInsights` if needed.

   ```bash
   umask 077
   export AZURE_CONFIG_DIR="$HOME/.azure-squad-personal" GH_CONFIG_DIR="$HOME/.config/gh-squad-personal"
   export AZURE_SUBSCRIPTION_ID='<personal-subscription-uuid>' AZURE_TENANT_ID='<personal-tenant-uuid>'
   export REPO_OWNER='<personal-login>' REPO_NAME='<target-repo>' RESOURCE_GROUP=rg-squad-claude
   az login --tenant "$AZURE_TENANT_ID" --use-device-code
   az account set --subscription "$AZURE_SUBSCRIPTION_ID"
   az account show --query '{user:user.name,subscription:id,tenant:tenantId}' -o table
   read -rsp 'Repository PAT: ' GH_TOKEN; echo; export GH_TOKEN
   gh api --hostname github.com user --jq .login
   ```

## Choose how to pay for inference

Choose **one** mode before deploying. No credentials are build arguments. The poller receives the GitHub PAT but never a model credential.

**Claude subscription.** With a personal plan that includes Claude Code, run `claude setup-token` locally and complete the browser sign-in using that account. Paste the generated token at the hidden prompt below. This uses subscription limits, not Console credits. Do not use `--bare`, copy a local credentials file, or share one personal token across users.

```bash
export CLAUDE_AUTH_MODE=subscription
read -rsp 'Claude setup token: ' CLAUDE_CODE_OAUTH_TOKEN; echo; export CLAUDE_CODE_OAUTH_TOKEN
```

**Anthropic API.** Create a separately billed Console API key in the intended Anthropic workspace and set its spending controls.

```bash
export CLAUDE_AUTH_MODE=api
read -rsp 'Anthropic Console API key: ' ANTHROPIC_API_KEY; echo; export ANTHROPIC_API_KEY
```

### Use Claude on Microsoft Foundry

Create a Claude model deployment in a Foundry resource you can use. Specify the **resource name** (not its URL) and your **deployment name** (not an assumed public model alias). The runner uses the job's user-assigned managed identity and routes its model aliases to that deployment. Do not set an Anthropic API key, a Claude subscription token or a Foundry key.

```bash
export CLAUDE_AUTH_MODE=foundry
export ANTHROPIC_FOUNDRY_RESOURCE='<foundry-resource-name>' ANTHROPIC_MODEL='<claude-deployment-name>'
```

## Build and deploy

```bash
# Optional: export LOCATION=centralus CRON_EXPRESSION='0 * * * *'
bash scripts/deploy-claude-aca.sh
unset CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY GH_TOKEN
```

The script builds [Dockerfile.claude](../docker/Dockerfile.claude) with `az acr build` and deploys its digest to `caj-squad-ralph-claude` and `caj-squad-session-claude`. The jobs use `AcrPull`, not registry passwords, and have separate queue-scoped identities. In direct modes the session reads `claude-credential` from ACA job secrets. Rotate it by redeploying with a fresh token or key. Never print the credential or compile live Bicep parameters to disk.

**Foundry only:** after deployment, grant the session identity inference access **before labeling an issue**. The application does not create or modify your Foundry model deployment:

```bash
principal=$(az identity show -g "$RESOURCE_GROUP" -n id-squad-session-claude --query principalId -o tsv)
scope=$(az cognitiveservices account show -g '<foundry-resource-group>' \
  -n "$ANTHROPIC_FOUNDRY_RESOURCE" --query id -o tsv)
az role assignment create --assignee-object-id "$principal" --assignee-principal-type ServicePrincipal \
  --role 'Cognitive Services User' --scope "$scope"
```

## Verify one session

1. In the target repository, create the `squad-claude` label if it does not exist. Apply **only that routing label** to a small open issue authored by the owner or a collaborator. Leave it on the issue while reviewing the PR. A correctly separated deployment produces a Claude session, not a Codex session.
2. Wait for cron or start the **poller**. The owner's `eyes` reaction means *enqueued*, not *completed*:

   ```bash
   az containerapp job start -g "$RESOURCE_GROUP" -n caj-squad-ralph-claude
   job=caj-squad-session-claude
   az containerapp job execution list -g "$RESOURCE_GROUP" -n "$job" -o table
   # While the replica is running:
   az containerapp job logs show -g "$RESOURCE_GROUP" -n "$job" --execution '<execution-name>' --container worker --follow
   ```

3. Verify the changes in the PR from `squad/claude/issue-<number>`. To request a revision, the personal owner posts an **inline review comment** starting with `/squad `. The wrapper owns Git publication; Claude is not given permission to merge or deploy. The session withholds publication if the model fails or edits protected policy files.

For completed sessions, search `log-squad-claude` in Log Analytics for the execution name. A `401` suggests an expired or wrong credential; for Foundry `403` or model-not-found, check resource-scoped RBAC, role propagation and the deployment name. A job claims one message for 65 minutes and has a one-hour hard limit. After three unsuccessful deliveries the next claim moves it to `squad-sessions-claude-poison`. Investigate the failure before re-enqueuing; never clear a queue to fix an authentication problem. Scale-to-zero does not eliminate storage, registry or model charges. For cleanup, delete only a dedicated resource group after checking its subscription and contents.

References: [Anthropic authentication](https://code.claude.com/docs/en/authentication), [headless Claude Code](https://code.claude.com/docs/en/headless), [Claude on Microsoft Foundry](https://code.claude.com/docs/en/microsoft-foundry), [other Squad runners](runners.md).
