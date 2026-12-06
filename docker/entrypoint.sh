#!/usr/bin/env bash
set -euo pipefail
umask 077
: "${GH_TOKEN:?Missing GH_TOKEN}" "${REPO_OWNER:?Missing REPO_OWNER}" "${REPO_NAME:?Missing REPO_NAME}"
[[ $REPO_OWNER =~ ^[a-zA-Z0-9][a-zA-Z0-9-]*$ && $REPO_NAME =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] ||
  { echo 'Invalid GitHub repository' >&2; exit 2; }
export GH_HOST=github.com GH_REPO="$REPO_OWNER/$REPO_NAME"
dir=$(cd -- "$(dirname -- "$0")" && pwd)
# Each image contains exactly one provider adapter, outside the checkout.
# shellcheck source=scripts/run-codex-worker.sh
source "$dir/provider.sh"
mode=${1:-${SQUAD_MODE:-session}}
case "$mode" in
  session)
    configure_session
    git config --global user.name "Squad $runner_name"
    git config --global user.email "${REPO_OWNER}@users.noreply.github.com"
    git config --global core.hooksPath /dev/null
    gh auth setup-git --hostname github.com
    ;;
  ralph) ;;
  *) echo 'Expected ralph or session' >&2; exit 2 ;;
esac
login=$(gh api user --jq .login)
[[ ${login,,} == "${REPO_OWNER,,}" ]] || { echo 'PAT does not belong to the personal repository owner' >&2; exit 2; }
az login --identity --client-id "${AZURE_CLIENT_ID:?Missing managed identity client ID}" --allow-no-subscriptions -o none
exec "$dir/queue-dispatch.sh" "$mode"
