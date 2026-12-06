#!/usr/bin/env bash
set -euo pipefail
umask 077
dir=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=scripts/run-codex-worker.sh
source "$dir/provider.sh"
api="repos/${GH_REPO:?}"
queue=(--account-name "${STORAGE_ACCOUNT:?}" --auth-mode login --only-show-errors)
work=${QUEUE_NAME:?}

# The owner PAT's eyes reaction is an enqueue receipt, not a completion marker.
enqueue() {
  local path=$1 count=$2 payload=$3 receipts
  if [[ $count != 0 ]]; then
    receipts=$(gh api --paginate --slurp "$api/$path/reactions?content=eyes&per_page=100")
    if jq -e --arg who "$REPO_OWNER" 'any(.[][]; (.user.login|ascii_downcase) == ($who|ascii_downcase))' <<<"$receipts" >/dev/null; then return; fi
  fi
  az storage message put "${queue[@]}" -q "$work" --content "$payload" -o none
  gh api --method POST "$api/$path/reactions" -f content=eyes --silent
  printf 'Enqueued %s\n' "$path"
}

poll() {
  local issues prs comments number eyes branch pr comment
  issues=$(gh api --paginate "$api/issues?state=open&labels=$issue_label&per_page=100" |
    jq -r --arg other "$other_label" '.[] | select(.pull_request == null and (.author_association | IN("OWNER","MEMBER","COLLABORATOR")))
      | select(all(.labels[]; (.name|ascii_downcase) != $other and (.name|ascii_downcase) != "squad-aca"))
      | [.number,.reactions.eyes] | @tsv')
  while read -r number eyes; do
    [[ -n $number ]] || continue
    enqueue "issues/$number" "$eyes" "{\"issue\":$number}"
  done <<<"$issues"
  prs=$(gh api --paginate "$api/pulls?state=open&per_page=100" |
    jq -r --arg repo "$GH_REPO" --arg prefix "$branch_prefix" '.[] | select((.head.repo.full_name // "" | ascii_downcase) == ($repo|ascii_downcase))
      | select(.head.ref | test("^" + $prefix + "[1-9][0-9]*$")) | [.number,.head.ref] | @tsv')
  while read -r pr branch; do
    [[ -n $pr ]] || continue
    comments=$(gh api --paginate "$api/pulls/$pr/comments?per_page=100" |
      jq -r --arg owner "$REPO_OWNER" '.[] | select((.user.login|ascii_downcase) == ($owner|ascii_downcase))
        | select(.body | test("^/squad([[:space:]]|$)")) | [.id,.reactions.eyes] | @tsv')
    while read -r comment eyes; do
      [[ -n $comment ]] || continue
      enqueue "pulls/comments/$comment" "$eyes" "{\"issue\":${branch##*-},\"pr\":$pr,\"comment\":$comment}"
    done <<<"$comments"
  done <<<"$prs"
}

consume() {
  local messages id receipt count payload
  messages=$(az storage message get "${queue[@]}" -q "$work" --num-messages 1 --visibility-timeout 3900 -o json)
  if [[ $(jq -e 'length' <<<"$messages") == 0 ]]; then echo 'No visible work'; return; fi
  id=$(jq -er '.[0].id' <<<"$messages")
  receipt=$(jq -er '.[0].popReceipt' <<<"$messages")
  count=$(jq -er '.[0].dequeueCount' <<<"$messages")
  payload=$(jq -er '.[0].content' <<<"$messages")
  if (( count > 3 )); then
    az storage message put "${queue[@]}" -q "${work}-poison" --content "$payload" -o none
    echo "Quarantined message $id after three deliveries" >&2
  else
    printf '%s\n' "$payload" | "$dir/provider.sh"
  fi
  # Do not call this on agent, push, PR, or poison-write failure.
  az storage message delete "${queue[@]}" -q "$work" --id "$id" --pop-receipt "$receipt" -o none
}

case "${1:?Expected ralph or session}" in
  ralph) poll ;;
  session) consume ;;
  *) exit 2 ;;
esac
