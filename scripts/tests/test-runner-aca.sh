#!/usr/bin/env bash
# Offline contract test: real git, disposable origin, fake Azure/GitHub/model.
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HOME="$tmp/home" TEST_STATE="$tmp/state" PATH="$tmp/bin:$PATH"
export GH_TOKEN=fixture-only REPO_OWNER=test-owner REPO_NAME=test-repo
export AZURE_CLIENT_ID=fixture STORAGE_ACCOUNT=fixture
runner=${1:?Specify codex or claude}
case "$runner" in
  codex)
    export QUEUE_NAME=squad-sessions LABEL=squad BRANCH=squad/issue-42
    export CODEX_AUTH_JSON_B64
    CODEX_AUTH_JSON_B64=$(printf '{"tokens":{"access_token":"fixture"}}' | base64) ;;
  claude)
    export QUEUE_NAME=squad-sessions-claude LABEL=squad-claude BRANCH=squad/claude/issue-42
    export CLAUDE_AUTH_MODE=subscription CLAUDE_CODE_OAUTH_TOKEN=token-fixture ;;
  *) exit 2 ;;
esac
mkdir -p "$HOME" "$TEST_STATE" "$tmp/bin" "$tmp/image"
install -m 755 "$root"/docker/{entrypoint,queue-dispatch}.sh "$root/scripts/run-session-worker.sh" "$tmp/image/"
install -m 555 "$root/scripts/run-$runner-worker.sh" "$tmp/image/provider.sh"
git config --global user.email test@example.invalid
git config --global user.name Fixture
git init -q -b main "$tmp/seed"
mkdir -p "$tmp/seed/.codex/agents" "$tmp/seed/.claude/agents" "$tmp/seed/.squad"
touch "$tmp/seed/.codex/agents/squad.toml" "$tmp/seed/.claude/agents/squad.md" "$tmp/seed/.squad/team.md"
git -C "$tmp/seed" add .
git -C "$tmp/seed" commit -qm seed
git clone --bare -q "$tmp/seed" "$tmp/origin"
git config --global "url.file://$tmp/origin.insteadOf" "https://github.com/$REPO_OWNER/$REPO_NAME.git"
export GIT_ALLOW_PROTOCOL=file

cat >"$tmp/bin/az" <<'SH'
#!/usr/bin/env bash
set -eu
case "$1 $2 ${3:-}" in
  'login --identity '*) ;;
  'storage message get') cat "$TEST_STATE/message" ;;
  'storage message delete') touch "$TEST_STATE/ack" ;;
  'storage message put') printf '%s\n' "$*" >>"$TEST_STATE/enqueued" ;;
  *) exit 91 ;;
esac
SH
cat >"$tmp/bin/gh" <<'SH'
#!/usr/bin/env bash
set -eu
case "$*" in
  'auth setup-git --hostname github.com') ;;
  'api user --jq .login') echo test-owner ;;
  *"issues?state=open&labels=$LABEL&"*) jq -cn --arg l "$LABEL" '
    [{number:42,author_association:"OWNER",labels:[{name:$l}],reactions:{eyes:0}},
     {number:43,author_association:"OWNER",labels:[{name:"squad"},{name:"squad-claude"}],reactions:{eyes:0}}]' ;;
  *'pulls?state=open'*) jq -cn --arg b "$BRANCH" '
    def pr($n;$ref): {number:$n,head:{repo:{full_name:"test-owner/test-repo"},ref:$ref}};
    [pr(51;$b), pr(52;if $b=="squad/issue-42" then "squad/claude/issue-42" else "squad/issue-42" end)]' ;;
  *'pulls/51/comments?per_page=100'*) echo '[{"id":123,"user":{"login":"test-owner"},"body":"/squad revise","reactions":{"eyes":0}}]' ;;
  *'pulls/comments/123/reactions'*) touch "$TEST_STATE/review-reaction" ;;
  *'issues/42/reactions'*) touch "$TEST_STATE/reaction" ;;
  'api repos/test-owner/test-repo/issues/42')
    jq -cn --arg route "${TEST_ISSUE_LABEL:-$LABEL}" '{number:42,state:"open",author_association:"OWNER",title:"fixture",body:"private-brief",labels:[{name:$route}]}' ;;
  'api repos/test-owner/test-repo/pulls/51')
    jq -cn --arg b "${TEST_PR_BRANCH:-$BRANCH}" '{state:"open",head:{repo:{full_name:"test-owner/test-repo"},ref:$b}}' ;;
  'api repos/test-owner/test-repo/pulls/comments/123')
    echo '{"id":123,"user":{"login":"test-owner"},"pull_request_url":"https://api.github.com/repos/test-owner/test-repo/pulls/51","body":"/squad fix tests"}' ;;
  'api --method GET '*'/pulls '*) if [[ -e $TEST_STATE/pr ]]; then echo 1; else echo 0; fi ;;
  'pr create '*) touch "$TEST_STATE/pr" ;;
  *) exit 92 ;;
esac
SH
cat >"$tmp/bin/codex" <<'SH'
#!/usr/bin/env bash
set -eu
[[ $* == '--ask-for-approval never exec --sandbox workspace-write --ephemeral -' && -z ${GH_TOKEN:-} && -z ${CODEX_AUTH_JSON_B64:-} ]]
if [[ ${CODEX_FALLBACK_PROVIDER:-openai} == openai ]]; then
  [[ $(stat -c %a "$CODEX_HOME/auth.json") == 600 ]]
else
  [[ ! -f $CODEX_HOME/auth.json && -n $AZURE_OPENAI_API_KEY ]]
fi
jq -e '.issue.body == "private-brief"' >/dev/null
echo run >>"$TEST_STATE/model"
echo 'private-brief: simulated private transcript' >&2
[[ ! -e $TEST_STATE/fail ]] || exit 42
echo change >>result.txt
SH
cat >"$tmp/bin/claude" <<'SH'
#!/usr/bin/env bash
set -eu
[[ $* == *'--agent squad --permission-mode dontAsk'* && $* == *'--strict-mcp-config'* && $* == *'--output-format json'* ]]
[[ -z ${GH_TOKEN:-} && -z ${CODEX_AUTH_JSON_B64:-} && -z ${ANTHROPIC_FOUNDRY_API_KEY:-} ]]
case "$CLAUDE_AUTH_MODE" in
  subscription) [[ -n $CLAUDE_CODE_OAUTH_TOKEN && -z ${ANTHROPIC_API_KEY:-} ]] ;;
  api) [[ -n $ANTHROPIC_API_KEY && -z ${CLAUDE_CODE_OAUTH_TOKEN:-} ]] ;;
  foundry) [[ $CLAUDE_CODE_USE_FOUNDRY == 1 && $ANTHROPIC_MODEL == fixture-model && -z ${ANTHROPIC_API_KEY:-} && -z ${CLAUDE_CODE_OAUTH_TOKEN:-} ]] ;;
  *) exit 1 ;;
esac
jq -e '.issue.body == "private-brief"' >/dev/null
echo run >>"$TEST_STATE/model"
[[ ! -e $TEST_STATE/fail ]] || exit 42
echo change >>result.txt
if [[ -e $TEST_STATE/model-error ]]; then
  echo '{"type":"result","subtype":"error_max_turns","is_error":true}'
else
  echo '{"type":"result","subtype":"success","is_error":false}'
fi
SH
chmod 755 "$tmp"/bin/*
run_job() { (cd "$(mktemp -d "$tmp/job.XXXXXXXX")" && "$tmp/image/entrypoint.sh" "$1"); }
message() {
  rm -f "$TEST_STATE/ack"
  jq -n --arg p "$1" --argjson count "${2:-1}" \
    '[{id:"fixture",popReceipt:"fixture",dequeueCount:$count,content:$p}]' >"$TEST_STATE/message"
}
export SQUAD_MODE=session
env -u CODEX_AUTH_JSON_B64 -u CLAUDE_CODE_OAUTH_TOKEN "$tmp/image/entrypoint.sh" ralph
grep -Fq '{"issue":42}' "$TEST_STATE/enqueued"
grep -Fq '{"issue":42,"pr":51,"comment":123}' "$TEST_STATE/enqueued"
[[ $(wc -l <"$TEST_STATE/enqueued") == 2 && -e $TEST_STATE/review-reaction ]]
[[ -e $TEST_STATE/reaction && ! -e $HOME/.codex/auth.json ]]
message '{"issue":42}'
touch "$TEST_STATE/fail"
rc=0; run_job session >"$tmp/log" 2>&1 || rc=$?
if [[ $rc != 42 ]]; then cat "$tmp/log" >&2; exit 1; fi
[[ $rc == 42 && ! -e $TEST_STATE/ack && ! -e $TEST_STATE/pr ]]
if grep -Fq private-brief "$tmp/log"; then exit 1; fi
rm "$TEST_STATE/fail"
run_job session
[[ -e $TEST_STATE/ack && -e $TEST_STATE/pr ]]
git --git-dir="$tmp/origin" show "$BRANCH:result.txt" | grep -qx change
rm "$TEST_STATE/pr" # Crash after push, before PR creation/ack.
message '{"issue":42}'
run_job session
[[ -e $TEST_STATE/ack && -e $TEST_STATE/pr && $(wc -l <"$TEST_STATE/model") == 2 ]]
message '{"issue":42,"pr":51,"comment":123}'
TEST_PR_BRANCH=squad/another-runner/issue-42 run_job session
[[ -e $TEST_STATE/ack && $(wc -l <"$TEST_STATE/model") == 2 ]]
message '{"issue":42,"pr":51,"comment":123}'
if [[ $runner == codex ]]; then
  rm "$HOME/.codex/auth.json" # Fresh Azure-only session, no OAuth state at all.
  CODEX_AUTH_JSON_B64='' CODEX_FALLBACK_PROVIDER=azure AZURE_OPENAI_API_KEY=private-fixture \
    AZURE_OPENAI_ENDPOINT=https://fixture.openai.azure.com AZURE_OPENAI_DEPLOYMENT=fixture run_job session
  grep -Fq 'https://fixture.openai.azure.com/openai/v1' "$HOME/.codex/config.toml"
  if grep -Fq private-fixture "$HOME/.codex/config.toml"; then exit 1; fi
else
  touch "$TEST_STATE/model-error"
  before=$(git --git-dir="$tmp/origin" rev-parse "$BRANCH")
  if CLAUDE_AUTH_MODE=api ANTHROPIC_API_KEY=key-fixture run_job session; then exit 1; fi
  [[ ! -e $TEST_STATE/ack && $(git --git-dir="$tmp/origin" rev-parse "$BRANCH") == "$before" ]]
  rm "$TEST_STATE/model-error"
  CLAUDE_AUTH_MODE=foundry ANTHROPIC_FOUNDRY_RESOURCE=test ANTHROPIC_MODEL=fixture-model run_job session
fi
expected=3; if [[ $runner == claude ]]; then expected=4; fi
[[ -e $TEST_STATE/ack && $(wc -l <"$TEST_STATE/model") == "$expected" ]]
message '{"issue":42}'
TEST_ISSUE_LABEL=not-a-runner-label run_job session
[[ -e $TEST_STATE/ack && $(wc -l <"$TEST_STATE/model") == "$expected" ]]
message '{"issue":"bad"}'
if run_job session; then exit 1; fi
[[ ! -e $TEST_STATE/ack ]]
message '{"issue":"bad"}' 4
run_job session
[[ -e $TEST_STATE/ack ]]
grep -Fq "${QUEUE_NAME}-poison" "$TEST_STATE/enqueued"
echo "PASS ($runner): routing, auth modes, failure, publication, replay, review and quarantine"
