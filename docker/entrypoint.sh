#!/usr/bin/env bash
set -euo pipefail
umask 077
: "${GH_TOKEN:?Missing GH_TOKEN}" "${REPO_OWNER:?Missing REPO_OWNER}" "${REPO_NAME:?Missing REPO_NAME}"
[[ $REPO_OWNER =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ && $REPO_NAME =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] ||
  { echo 'Invalid GitHub repository' >&2; exit 2; }
export GH_HOST=github.com GH_REPO="$REPO_OWNER/$REPO_NAME"
dir=$(cd -- "$(dirname -- "$0")" && pwd)
mode=${1:-${SQUAD_MODE:-session}}
case "$mode" in
  session)
    : "${CODEX_AUTH_JSON_B64:?Missing CODEX_AUTH_JSON_B64}"
    export CODEX_HOME="$HOME/.codex"
    install -d -m 700 "$CODEX_HOME"
    printf '%s' "$CODEX_AUTH_JSON_B64" | base64 -d >"$CODEX_HOME/auth.json"
    chmod 600 "$CODEX_HOME/auth.json"
    unset CODEX_AUTH_JSON_B64
    jq -e '.tokens.access_token | type == "string" and length > 0' "$CODEX_HOME/auth.json" >/dev/null ||
      { echo 'Expected a Codex device-login auth.json' >&2; exit 2; }
    echo 'daemon_auto_start = false' >"$CODEX_HOME/config.toml"
    case "${CODEX_FALLBACK_PROVIDER:-openai}" in
      azure)
        : "${AZURE_OPENAI_API_KEY:?Missing Azure inference key}" "${AZURE_OPENAI_ENDPOINT:?Missing Azure endpoint}"
        endpoint=${AZURE_OPENAI_ENDPOINT%/}
        endpoint=${endpoint%/openai/v1}
        [[ $endpoint =~ ^https://[a-zA-Z0-9-]+\.(openai\.azure\.com|services\.ai\.azure\.com)$ &&
           ${AZURE_OPENAI_DEPLOYMENT:-} =~ ^[a-zA-Z0-9_.-]+$ ]] ||
          { echo 'Invalid Azure resource endpoint or deployment name' >&2; exit 2; }
        cat >>"$CODEX_HOME/config.toml" <<EOF
model = "$AZURE_OPENAI_DEPLOYMENT"
model_provider = "azure"
[model_providers.azure]
name = "Azure OpenAI"
base_url = "$endpoint/openai/v1"
env_key = "AZURE_OPENAI_API_KEY"
wire_api = "responses"
EOF
        ;;
      openai) unset AZURE_OPENAI_API_KEY ;;
      *) echo 'Unknown CODEX_FALLBACK_PROVIDER' >&2; exit 2 ;;
    esac
    cat >>"$CODEX_HOME/config.toml" <<'EOF'
[shell_environment_policy]
inherit = "core"
exclude = ["*TOKEN*", "*KEY*", "IDENTITY_*", "MSI_*"]
EOF
    git config --global user.name 'Squad Codex'
    git config --global user.email "${REPO_OWNER}@users.noreply.github.com"
    git config --global core.hooksPath /dev/null
    gh auth setup-git --hostname github.com
    ;;
  ralph) ;; # Never give the scheduled dispatcher model credentials.
  *) echo 'Expected ralph or session' >&2; exit 2 ;;
esac
login=$(gh api user --jq .login)
[[ ${login,,} == "${REPO_OWNER,,}" ]] || { echo 'PAT does not belong to the personal repository owner' >&2; exit 2; }
az login --identity --client-id "${AZURE_CLIENT_ID:?Missing managed identity client ID}" --allow-no-subscriptions -o none
exec "$dir/codex-dispatch.sh" "$mode"
