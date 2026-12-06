#!/usr/bin/env bash
set -euo pipefail
umask 077
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
: "${AZURE_SUBSCRIPTION_ID:?Specify your personal subscription UUID}" "${AZURE_TENANT_ID:?Specify your personal tenant UUID}"
: "${REPO_OWNER:?Specify the personal GitHub login}" "${REPO_NAME:?Specify its repository}"
: "${GH_TOKEN:?Supply a repository-scoped personal PAT}" "${CODEX_AUTH_JSON_B64:?Supply base64 device-login credentials}"
rg=${RESOURCE_GROUP:-rg-squad-codex}
location=${LOCATION:-centralus}
provider=${CODEX_FALLBACK_PROVIDER:-openai}
case "$provider" in
  azure) : "${AZURE_OPENAI_ENDPOINT:?}" "${AZURE_OPENAI_DEPLOYMENT:?}" "${AZURE_OPENAI_API_KEY:?}" ;;
  openai) unset AZURE_OPENAI_API_KEY ;;
  *) echo 'CODEX_FALLBACK_PROVIDER must be openai or azure' >&2; exit 2 ;;
esac
sub=(--subscription "$AZURE_SUBSCRIPTION_ID")
tenant=$(az account show "${sub[@]}" --query tenantId -o tsv)
[[ ${tenant,,} == "${AZURE_TENANT_ID,,}" ]] || { echo 'Azure tenant mismatch' >&2; exit 2; }
login=$(gh api --hostname github.com user --jq .login)
[[ ${login,,} == "${REPO_OWNER,,}" ]] || { echo 'Personal GitHub owner mismatch' >&2; exit 2; }
gh api --hostname github.com "repos/$REPO_OWNER/$REPO_NAME" --silent
printf '%s' "$CODEX_AUTH_JSON_B64" | base64 -d | jq -e '.tokens.access_token | type == "string" and length > 0' >/dev/null

group=("${sub[@]}" --resource-group "$rg")
az group create "${sub[@]}" --name "$rg" --location "$location" -o none
foundation=$(az deployment group create "${group[@]}" --name codex-foundation \
  --template-file "$root/infra/bicep/foundation.bicep" --parameters location="$location" --query properties.outputs -o json)
acr=$(jq -er '.acrName.value' <<<"$foundation")
storage=$(jq -er '.storageAccount.value' <<<"$foundation")

# Positive build-context allowlist: never send this checkout, credentials, or
# deploy.outputs.json to ACR Tasks. Do not weaken the Copilot .dockerignore.
context=$(mktemp -d)
trap 'rm -rf -- "$context"' EXIT
for path in docker/Dockerfile.codex docker/entrypoint.sh docker/codex-dispatch.sh scripts/run-codex-worker.sh; do
  install -D -m 644 "$root/$path" "$context/$path"
done
tag="build-$(date -u +%Y%m%dT%H%M%SZ)-${context##*.}"
az acr build "${group[@]}" --registry "$acr" --platform linux/amd64 --image "squad-codex:$tag" \
  --file "$context/docker/Dockerfile.codex" --build-arg "DOTNET_CHANNEL=${DOTNET_CHANNEL:-10.0}" "$context"
digest=$(az acr repository show "${sub[@]}" --name "$acr" --image "squad-codex:$tag" --query digest -o tsv)
[[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || { echo 'Could not resolve the built manifest digest' >&2; exit 1; }

# Bicep reads the secure parameters from the environment, never from argv.
LOCATION="$location" CODEX_ACR="$acr" CODEX_STORAGE="$storage" CODEX_DIGEST="$digest" \
  az deployment group create "${group[@]}" --name codex-jobs \
    --parameters "$root/infra/bicep/jobs.bicepparam" --output none
printf 'Deployed %s/squad-codex@%s in %s. Queue: %s/squad-sessions\n' "$acr" "$digest" "$rg" "$storage"
