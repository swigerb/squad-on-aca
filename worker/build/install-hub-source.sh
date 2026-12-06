#!/usr/bin/env bash
set -euo pipefail

commit="${1:-}"
if [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
  echo "Squad Hub source installs require a full 40-character commit SHA" >&2
  exit 64
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
git init -q "$work/src"
git -C "$work/src" fetch --quiet --depth=1 --no-tags https://github.com/swigerb/squad-hub.git "$commit"
git -C "$work/src" checkout --quiet --detach "$commit"

# Install the packed files, not a symlink to the temporary checkout.
cd "$work/src"
tarball="$(npm pack --offline --ignore-scripts --silent --pack-destination "$work")"
cd "$work"
npm install -g --offline --ignore-scripts --no-audit --no-fund "./$tarball"
