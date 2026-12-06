#!/usr/bin/env bash
# Offline contract test: real git, disposable origin, fake Azure/GitHub/model.
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export HOME="$tmp/home" TEST_STATE="$tmp/state" PATH="$tmp/bin:$PATH"
export GH_TOKEN=fixture-only REPO_OWNER=test-owner REPO_NAME=test-repo
export AZURE_CLIENT_ID=fixture STORAGE_ACCOUNT=fixture QUEUE_NAME=squad-sessions
export CODEX_AUTH_JSON_B64
CODEX_AUTH_JSON_B64=$(printf '{"tokens":{"access_token":"fixture"}}' | base64)
mkdir -p "$HOME" "$TEST_STATE" "$tmp/bin" "$tmp/image"
install -m 755 "$root"/docker/*.sh "$root/scripts/run-codex-worker.sh" "$tmp/image/"
git config --global user.email test@example.invalid
git config --global user.name Fixture
git init -q -b main "$tmp/seed"
mkdir -p "$tmp/seed/.codex/agents" "$tmp/seed/.squad"
touch "$tmp/seed/.codex/agents/squad.toml" "$tmp/seed/.squad/team.md"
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
  *'issues?state=open&labels=squad'*) printf '42\t0\n' ;;
  *'pulls?state=open'*) echo '[]' ;;
  *'issues/42/reactions'*) touch "$TEST_STATE/reaction" ;;
  'api repos/test-owner/test-repo/issues/42')
    echo '{"number":42,"state":"open","author_association":"OWNER","title":"fixture","body":"private-brief","labels":[{"name":"squad"}]}' ;;
  'api repos/test-owner/test-repo/pulls/51') echo '{"state":"open","head":{"repo":{"full_name":"test-owner/test-repo"},"ref":"squad/issue-42"}}' ;;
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
[[ $* == 'exec --full-auto --ephemeral -' && -z ${GH_TOKEN:-} && -z ${CODEX_AUTH_JSON_B64:-} ]]
[[ $(stat -c %a "$CODEX_HOME/auth.json") == 600 ]]
jq -e '.issue.body == "private-brief"' >/dev/null
echo run >>"$TEST_STATE/model"
echo 'private-brief: simulated private transcript' >&2
[[ ! -e $TEST_STATE/fail ]] || exit 42
echo change >>result.txt
SH
chmod 755 "$tmp"/bin/*
run_job() { (cd "$(mktemp -d "$tmp/job.XXXXXXXX")" && "$tmp/image/entrypoint.sh" "$1"); }
message() {
  rm -f "$TEST_STATE/ack"
  jq -n --arg p "$1" --argjson count "${2:-1}" \
    '[{id:"fixture",popReceipt:"fixture",dequeueCount:$count,content:$p}]' >"$TEST_STATE/message"
}
export SQUAD_MODE=session
env -u CODEX_AUTH_JSON_B64 "$tmp/image/entrypoint.sh" ralph
grep -Fq '{"issue":42}' "$TEST_STATE/enqueued"
[[ -e $TEST_STATE/reaction && ! -e $HOME/.codex/auth.json ]]
message '{"issue":42}'
touch "$TEST_STATE/fail"
rc=0; run_job session >"$tmp/log" 2>&1 || rc=$?
[[ $rc == 42 && ! -e $TEST_STATE/ack && ! -e $TEST_STATE/pr ]]
if grep -Fq private-brief "$tmp/log"; then exit 1; fi
rm "$TEST_STATE/fail"
run_job session
[[ -e $TEST_STATE/ack && -e $TEST_STATE/pr ]]
git --git-dir="$tmp/origin" show squad/issue-42:result.txt | grep -qx change
rm "$TEST_STATE/pr" # Crash after push, before PR creation/ack.
message '{"issue":42}'
run_job session
[[ -e $TEST_STATE/ack && -e $TEST_STATE/pr && $(wc -l <"$TEST_STATE/model") == 2 ]]
message '{"issue":42,"pr":51,"comment":123}'
CODEX_FALLBACK_PROVIDER=azure AZURE_OPENAI_API_KEY=private-fixture \
  AZURE_OPENAI_ENDPOINT=https://fixture.openai.azure.com AZURE_OPENAI_DEPLOYMENT=fixture run_job session
grep -Fq 'https://fixture.openai.azure.com/openai/v1' "$HOME/.codex/config.toml"
if grep -Fq private-fixture "$HOME/.codex/config.toml"; then exit 1; fi
[[ -e $TEST_STATE/ack && $(wc -l <"$TEST_STATE/model") == 3 ]]
message '{"issue":"bad"}'
if run_job session; then exit 1; fi
[[ ! -e $TEST_STATE/ack ]]
message '{"issue":"bad"}' 4
run_job session
[[ -e $TEST_STATE/ack ]]
grep -Fq 'squad-sessions-poison' "$TEST_STATE/enqueued"
echo 'PASS: dispatch, failure, publication, replay, review, invalid input and quarantine'
