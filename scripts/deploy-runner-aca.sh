#!/usr/bin/env bash
set -euo pipefail
umask 077
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
: "${AZURE_SUBSCRIPTION_ID:?Specify your personal subscription UUID}" "${AZURE_TENANT_ID:?Specify your personal tenant UUID}"
: "${REPO_OWNER:?Specify the personal GitHub login}" "${REPO_NAME:?Specify its repository}"
: "${GH_TOKEN:?Supply a repository-scoped personal PAT}"
runner=${1:?Expected claude or codex}
rg=${RESOURCE_GROUP:-rg-squad-$runner}
location=${LOCATION:-centralus}
case "$runner" in
  claude) provider="claude-${CLAUDE_AUTH_MODE:-subscription}"; queue=squad-sessions-claude ;;
  codex) provider=${CODEX_FALLBACK_PROVIDER:-openai}; queue=squad-sessions
    [[ $provider == openai || $provider == azure ]] || { echo 'Invalid Codex provider' >&2; exit 2; } ;;
  *) echo 'Unknown runner' >&2; exit 2 ;;
esac
# Never send an unrelated provider's credential as a deployment parameter.
unset RUNNER_CREDENTIAL
case "$provider" in
  azure) : "${AZURE_OPENAI_ENDPOINT:?}" "${AZURE_OPENAI_DEPLOYMENT:?}"
    export RUNNER_CREDENTIAL=${AZURE_OPENAI_API_KEY:?Missing Azure inference key} ;;
  openai) export RUNNER_CREDENTIAL=${CODEX_AUTH_JSON_B64:?Missing device-login credentials}
    printf '%s' "$RUNNER_CREDENTIAL" | base64 -d | jq -e '.tokens.access_token | type == "string" and length > 0' >/dev/null ;;
  claude-subscription) export RUNNER_CREDENTIAL=${CLAUDE_CODE_OAUTH_TOKEN:?Missing Claude setup token} ;;
  claude-api) export RUNNER_CREDENTIAL=${ANTHROPIC_API_KEY:?Missing Anthropic Console API key} ;;
  claude-foundry)
    [[ ${ANTHROPIC_FOUNDRY_RESOURCE:-} =~ ^[a-zA-Z0-9-]+$ && ${ANTHROPIC_MODEL:-} =~ ^[a-zA-Z0-9_.-]+$ ]] ||
      { echo 'Set the Foundry resource and Claude deployment names' >&2; exit 2; } ;;
  *) echo 'Unknown Claude authentication mode' >&2; exit 2 ;;
esac
sub=(--subscription "$AZURE_SUBSCRIPTION_ID")
tenant=$(az account show "${sub[@]}" --query tenantId -o tsv)
[[ ${tenant,,} == "${AZURE_TENANT_ID,,}" ]] || { echo 'Azure tenant mismatch' >&2; exit 2; }
login=$(gh api --hostname github.com user --jq .login)
[[ ${login,,} == "${REPO_OWNER,,}" ]] || { echo 'Personal GitHub owner mismatch' >&2; exit 2; }
gh api --hostname github.com "repos/$REPO_OWNER/$REPO_NAME" --silent

group=("${sub[@]}" --resource-group "$rg")
az group create "${sub[@]}" --name "$rg" --location "$location" -o none
foundation=$(az deployment group create "${group[@]}" --name "$runner-foundation" \
  --template-file "$root/infra/bicep/foundation.bicep" --parameters location="$location" runner="$runner" --query properties.outputs -o json)
acr=$(jq -er '.acrName.value' <<<"$foundation")
storage=$(jq -er '.storageAccount.value' <<<"$foundation")

# Positive build-context allowlist: never send this checkout, credentials, or
# deploy.outputs.json to ACR Tasks. Do not weaken the Copilot .dockerignore.
context=$(mktemp -d)
trap 'rm -rf -- "$context"' EXIT
for path in "docker/Dockerfile.$runner" docker/entrypoint.sh docker/install-runner-tools.sh docker/queue-dispatch.sh \
  scripts/run-session-worker.sh "scripts/run-$runner-worker.sh"; do
  install -D -m 644 "$root/$path" "$context/$path"
done
tag="build-$(date -u +%Y%m%dT%H%M%SZ)-${context##*.}"
az acr build "${group[@]}" --registry "$acr" --platform linux/amd64 --image "squad-$runner:$tag" \
  --file "$context/docker/Dockerfile.$runner" --build-arg "DOTNET_CHANNEL=${DOTNET_CHANNEL:-10.0}" "$context"
digest=$(az acr repository show "${sub[@]}" --name "$acr" --image "squad-$runner:$tag" --query digest -o tsv)
[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || { echo 'Could not resolve the built manifest digest' >&2; exit 1; }

# Bicep reads the secure parameters from the environment, never from argv.
LOCATION="$location" RUNNER_ACR="$acr" RUNNER_STORAGE="$storage" RUNNER_DIGEST="$digest" RUNNER_PROVIDER="$provider" \
  az deployment group create "${group[@]}" --name "$runner-jobs" \
    --parameters "$root/infra/bicep/jobs.bicepparam" --output none
printf 'Deployed %s/squad-%s@%s in %s. Queue: %s/%s\n' "$acr" "$runner" "$digest" "$rg" "$storage" "$queue"
