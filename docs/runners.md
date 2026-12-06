# Choose a runner for Squad on ACA

Choose the account that will pay for model use. **Every route needs an Azure subscription for hosting.** An Azure subscription pays for ACA, ACR, storage and logs; by itself it does not grant access to GitHub Copilot, ChatGPT, Claude Code or a Foundry model. Keep personal and work credentials separate. Use only repositories you are authorized to send to the selected provider.

## Anthropic

Use the **Claude Code** runner with an eligible Claude subscription. Run `claude setup-token` locally and give the **session job only** the resulting `CLAUDE_CODE_OAUTH_TOKEN`. If you'd rather pay for API use, select Anthropic Console mode and supply `ANTHROPIC_API_KEY` instead. These are different billing routes; do not supply both or copy your desktop credential store.

The [Claude setup guide](claude-aca-setup.md) covers initializing Squad, building `squad-claude` in your private ACR, deploying the jobs and verifying a PR from an issue labeled `squad-claude`. For an Azure-billed Claude deployment, use the Foundry route below.

## Microsoft, including Azure

| What you have | What to run | How to authenticate |
| --- | --- | --- |
| A GitHub Copilot entitlement with CLI access | The default Copilot runner. Follow the [quick start](../README.md#quick-start) and [operations runbook](runbook.md). | Use a GitHub identity entitled to Copilot and permitted by organization policy. A fine-grained PAT with the **Copilot Requests** account permission can be passed as `COPILOT_GITHUB_TOKEN`; keep the repository automation PAT separate. See [GitHub's CLI authentication guide](https://docs.github.com/en/copilot/how-tos/copilot-cli/set-up-copilot-cli/authenticate-copilot-cli). A Microsoft 365 Copilot license alone is not this entitlement. |
| An Azure OpenAI or Microsoft Foundry resource with a Responses-compatible OpenAI deployment | The Codex worker with `CODEX_FALLBACK_PROVIDER=azure`. Follow [Azure inference with Codex](codex-aca-setup.md#use-an-azure-model-deployment). | Supply your resource endpoint, deployment name and inference key. This route does not require a ChatGPT subscription or device login. |
| A Microsoft Foundry resource with a Claude deployment | The Claude worker with `CLAUDE_AUTH_MODE=foundry`. Follow [Claude on Microsoft Foundry](claude-aca-setup.md#use-claude-on-microsoft-foundry). | Grant the session's user-assigned managed identity inference access on that resource. No Anthropic key or Claude subscription token is needed. |

Foundry requires an available model, quota and an authorized deployment in your subscription. It bills inference separately from ACA. Running the CLI in an Azure container does not, on its own, select a Foundry endpoint or determine where inference takes place.

## OpenAI

Use the **Codex** worker with a ChatGPT plan that includes Codex. In the target repo, run `squad init --client codex` (or `squad upgrade --client codex`). Sign in locally with `codex login --device-auth`, then follow the [Codex setup guide](codex-aca-setup.md#prepare-the-personal-accounts) to store the encoded OAuth JSON as an ACA secret. The personal subscription route uses ChatGPT limits, not a separately billed OpenAI API key.

From the infrastructure checkout, run `bash scripts/deploy-codex-aca.sh`. Apply the `squad` label to an eligible issue. The scheduled poller sends it to an isolated Codex job, which publishes `squad/issue-<number>` for review. See [how to trigger the poller, stream logs and verify the PR](codex-aca-setup.md#trigger-and-verify-a-session).

## Run providers side by side

Use one routing label per issue: `squad-claude` for Claude, `squad` for Codex, or the separately configured Copilot trigger (`squad-aca` by default for Ralph). Use the hyphen in `squad-claude`: Squad reserves `squad:*` for team-member assignments. Codex and Claude ignore ambiguous issues and consume separate queues. Inline `/squad` feedback follows the PR's branch: `squad/claude/issue-<n>` or `squad/issue-<n>`. If you customized Copilot Actions or Watch triggers, exclude the other runners' work there too. Redeploy an older Codex worker before enabling both on the same repository.
