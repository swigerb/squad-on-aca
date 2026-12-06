#!/usr/bin/env bash
# Adapter sourced by the entrypoint, poller and session wrapper.
# shellcheck disable=SC2034
runner_name=Codex issue_label=squad other_label=squad-claude branch_prefix=squad/issue- projection=.codex/agents/squad.toml

configure_session() {
  export CODEX_HOME="$HOME/.codex"
  install -d -m 700 "$CODEX_HOME"
  echo 'daemon_auto_start = false' >"$CODEX_HOME/config.toml"
  case "${CODEX_FALLBACK_PROVIDER:-openai}" in
    openai)
      : "${CODEX_AUTH_JSON_B64:?Missing CODEX_AUTH_JSON_B64}"
      printf '%s' "$CODEX_AUTH_JSON_B64" | base64 -d >"$CODEX_HOME/auth.json"
      chmod 600 "$CODEX_HOME/auth.json"
      jq -e '.tokens.access_token | type == "string" and length > 0' "$CODEX_HOME/auth.json" >/dev/null ||
        { echo 'Expected a Codex device-login auth.json' >&2; return 2; }
      unset AZURE_OPENAI_API_KEY
      ;;
    azure)
      : "${AZURE_OPENAI_API_KEY:?Missing Azure inference key}" "${AZURE_OPENAI_ENDPOINT:?Missing Azure endpoint}"
      local endpoint=${AZURE_OPENAI_ENDPOINT%/}
      endpoint=${endpoint%/openai/v1}
      [[ $endpoint =~ ^https://[a-zA-Z0-9-]+\.(openai\.azure\.com|services\.ai\.azure\.com)$ &&
         ${AZURE_OPENAI_DEPLOYMENT:-} =~ ^[a-zA-Z0-9_.-]+$ ]] ||
        { echo 'Invalid Azure resource endpoint or deployment name' >&2; return 2; }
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
    *) echo 'Unknown CODEX_FALLBACK_PROVIDER' >&2; return 2 ;;
  esac
  unset CODEX_AUTH_JSON_B64
  cat >>"$CODEX_HOME/config.toml" <<'EOF'
[shell_environment_policy]
inherit = "core"
exclude = ["*TOKEN*", "*KEY*", "IDENTITY_*", "MSI_*"]
EOF
}
run_model() {
  unset IDENTITY_HEADER IDENTITY_ENDPOINT MSI_ENDPOINT MSI_SECRET
  timeout --kill-after=15s 45m codex --ask-for-approval never exec --sandbox workspace-write --ephemeral -
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  # shellcheck source=scripts/run-session-worker.sh
  source "$(dirname -- "$0")/run-session-worker.sh"
fi
