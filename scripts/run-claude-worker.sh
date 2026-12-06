#!/usr/bin/env bash
# shellcheck disable=SC2034
runner_name=Claude issue_label=squad-claude other_label=squad branch_prefix=squad/claude/issue- projection=.claude/agents/squad.md

configure_session() {
  unset ANTHROPIC_AUTH_TOKEN ANTHROPIC_FOUNDRY_API_KEY ANTHROPIC_FOUNDRY_AUTH_TOKEN
  case "${CLAUDE_AUTH_MODE:?Missing CLAUDE_AUTH_MODE}" in
    subscription)
      : "${CLAUDE_CODE_OAUTH_TOKEN:?Missing subscription setup token}"
      unset ANTHROPIC_API_KEY CLAUDE_CODE_USE_FOUNDRY ;;
    api)
      : "${ANTHROPIC_API_KEY:?Missing Anthropic Console API key}"
      unset CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CODE_USE_FOUNDRY ;;
    foundry)
      [[ ${ANTHROPIC_FOUNDRY_RESOURCE:-} =~ ^[a-zA-Z0-9-]+$ && ${ANTHROPIC_MODEL:-} =~ ^[a-zA-Z0-9_.-]+$ ]] ||
        { echo 'Foundry mode requires a resource name and Claude deployment name' >&2; return 2; }
      unset ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN
      export CLAUDE_CODE_USE_FOUNDRY=1 ANTHROPIC_DEFAULT_SONNET_MODEL="$ANTHROPIC_MODEL" \
        ANTHROPIC_DEFAULT_OPUS_MODEL="$ANTHROPIC_MODEL" ANTHROPIC_DEFAULT_HAIKU_MODEL="$ANTHROPIC_MODEL" ;;
    *) echo 'CLAUDE_AUTH_MODE must be subscription, api, or foundry' >&2; return 2 ;;
  esac
}

run_model() {
  if [[ $CLAUDE_AUTH_MODE != foundry ]]; then
    unset IDENTITY_HEADER IDENTITY_ENDPOINT MSI_ENDPOINT MSI_SECRET
  fi
  local result
  # Load only the image's Squad state MCP server, not arbitrary repo servers.
  result=$(timeout --kill-after=15s 45m claude -p --agent squad --permission-mode dontAsk \
    --strict-mcp-config --mcp-config '{"mcpServers":{"squad_state":{"command":"/usr/local/bin/squad","args":["state-mcp"]}}}' \
    --settings '{"disableAllHooks":true}' --no-session-persistence --max-turns 35 --output-format json \
    --allowedTools 'Agent,Read,Edit,Write,Glob,Grep,mcp__squad_state__*,Bash(dotnet build *),Bash(dotnet test *)') || return $?
  jq -e '.type == "result" and .subtype == "success" and .is_error == false' <<<"$result" >/dev/null
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  # shellcheck source=scripts/run-session-worker.sh
  source "$(dirname -- "$0")/run-session-worker.sh"
fi
