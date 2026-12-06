#!/usr/bin/env bash
# Smoke-tests a BUILT worker image (worker/Dockerfile) with no Azure, no
# credentials and no repository clone. CI builds the image on a GitHub-hosted
# runner and runs this, so a broken image fails a pull request instead of the
# first `az acr build` of a deploy. Not a run-tests.sh suite (no test_ prefix):
# it needs Docker and a built image.
#
# Usage: worker/tests/image-smoke.sh <image-ref>
set -euo pipefail

image="${1:?usage: image-smoke.sh <image-ref>}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dockerfile="$repo_root/worker/Dockerfile"
entrypoint="$repo_root/worker/entrypoint.sh"

want_squad="$(sed -n 's/^ARG SQUAD_VERSION=//p' "$dockerfile" | head -n 1)"
want_hub="$(sed -n 's/^ARG SQUAD_HUB_SPEC=//p' "$dockerfile" | head -n 1)"
want_copilot="$(sed -n 's/^ARG COPILOT_VERSION=//p' "$dockerfile" | head -n 1)"
if [[ -z "$want_squad" || -z "$want_hub" || -z "$want_copilot" ]]; then
  echo "FAIL: could not read the Squad, squad-hub and Copilot pins from worker/Dockerfile"
  exit 1
fi
# Issue #189: the scanner-fix floors, read from where the build takes them.
mapfile -t az_floors < <(sed -n 's/^\([A-Za-z0-9._-]\{1,\}==[^ \\]\{1,\}\).*/\1/p' "$repo_root/worker/build/az-python-overlay.txt")
# One "<dir>|<name>|<version>" per overlay (<dir> may hold "$(npm root -g)").
mapfile -t npm_floors < <(sed -n 's/.*npm-package-overlay\.sh "\([^"]*\)" \([^ ]*\) \([^ ]*\) \\$/\1|\2|\3/p' "$dockerfile")
if [[ "${#az_floors[@]}" -eq 0 || "${#npm_floors[@]}" -eq 0 ]]; then
  echo "FAIL: could not read the overlay floors from worker/build/az-python-overlay.txt and worker/Dockerfile"
  exit 1
fi

work="$(mktemp -d)"
collector_pid=""
cleanup() {
  [[ -n "$collector_pid" ]] && kill "$collector_pid" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

fails=0
check() {
  local name="$1" out
  shift
  if out="$("$@" 2>&1)"; then
    echo "PASS: $name"
  else
    echo "FAIL: $name"
    printf '%s\n' "$out" | tail -n 40 | sed 's/^/    /'
    fails=$((fails + 1))
  fi
}
as_root() { docker run --rm --entrypoint bash "$image" -c "$1"; }
as_squad() { docker run --rm --user squad --entrypoint bash "$image" -c "$1"; }

check "squad --version is the pinned $want_squad" \
  as_root "v=\$(squad --version | tr -d '[:space:]'); v=\${v#v}; echo \"squad --version: \$v\"; [ \"\$v\" = '$want_squad' ] && [ \"\$(readlink -f /opt/squad)\" = '/opt/squad-$want_squad' ]"

check "Copilot CLI $want_copilot is the root-owned release binary and runs for the squad user" \
  as_squad "set -euo pipefail; [ \"\$(readlink -f /usr/local/bin/copilot)\" = '/opt/copilot-$want_copilot/copilot' ]; [ \"\$(stat -c %U /opt/copilot-$want_copilot/copilot)\" = root ]; [ ! -w /opt/copilot-$want_copilot/copilot ]; v=\$(copilot --no-auto-update --version | head -n 1); echo \"\$v\"; [ \"\$v\" = 'GitHub Copilot CLI $want_copilot.' ]"

# Issue #169: the release binary unpacks its real package on first run. It must
# run the copy unpacked at build time into the root-owned, read-only
# COPILOT_PKG_CACHE_HOME -- never unpack a user-writable copy into $HOME that an
# agent could edit before the next Copilot run in the same container.
check "Copilot runs its root-owned build-time package and unpacks nothing into the squad user's HOME" \
  as_squad "set -euo pipefail; pkg=\"\$COPILOT_PKG_CACHE_HOME/pkg/linux-x64/$want_copilot\"; [ -f \"\$pkg/.extraction-complete\" ]; [ -z \"\$(find \"\$COPILOT_PKG_CACHE_HOME\" ! -user root -print -quit)\" ]; [ -z \"\$(find \"\$COPILOT_PKG_CACHE_HOME\" -perm /222 -print -quit)\" ]; cd ~; copilot --no-auto-update help permissions | grep -q 'Permissions:'; [ ! -e ~/.cache/copilot/pkg ]; [ ! -e ~/.copilot/pkg ]"

check "squad-hub 0.7.4 runs hooks and reports oneshot capabilities offline as the worker user" \
  docker run --rm --network none --user squad --entrypoint bash "$image" -euc '
    set -o pipefail
    [ "$(cat /etc/squad-hub-spec)" = "$1" ]
    [ "$(squad-hub --version)" = 0.7.4 ]
    export HOME="$(mktemp -d)"
    export COPILOT_HOME="$HOME/.copilot"
    squad-hub hooks install
    squad-hub hooks status | grep -Fx "up to date"
    squad-hub hooks remove
    squad-hub oneshot --capabilities | node -e "const c=JSON.parse(require(\"fs\").readFileSync(0)); process.exit(c.protocolVersion === 1 && c.requiredModel === true ? 0 : 1)"
  ' _ "$want_hub"

check "gh, az and git run" \
  as_root "set -e; gh --version; az version --output none; git --version"

# Issue #189: the build raised scanner-flagged packages in three trees it does
# not own to pinned floors. Each must still be at or above its floor, nothing
# may be left broken, and the Squad bundle must be back to root-owned and
# read-only after the swap.
az_python_floors() {
  docker run --rm -i --entrypoint /opt/az/bin/python3 "$image" - "${az_floors[@]}" <<'PY'
import importlib.metadata as metadata
import subprocess
import sys
from pip._vendor.packaging.version import Version

low = []
for pin in sys.argv[1:]:
    name, floor = pin.split("==")
    try:
        have = metadata.version(name)
    except metadata.PackageNotFoundError:
        print(f"{name}: not installed (the Azure CLI no longer ships it)")
        continue
    print(f"{name} {have} (floor {floor})")
    if Version(have) < Version(floor):
        low.append(name)
if low:
    print("below the floor: " + ", ".join(low))
check = subprocess.run([sys.executable, "-m", "pip", "check", "--disable-pip-version-check"])
sys.exit(1 if low or check.returncode else 0)
PY
}
check "the Azure CLI's Python packages are at or above the overlay floors and pip check passes" az_python_floors

npm_package_floors() {
  docker run --rm -i --entrypoint node "$image" - "$want_squad" "${npm_floors[@]}" <<'JS'
const { execSync } = require("child_process");
const fs = require("fs");
const path = require("path");
const npmRoot = execSync("npm root -g").toString().trim();
const semver = require(path.join(npmRoot, "npm/node_modules/semver"));
const [squadVersion, ...overlays] = process.argv.slice(2);
let bad = 0;
for (const overlay of overlays) {
  const [template, name, floor] = overlay.split("|");
  const dir = template.replace("$(npm root -g)", npmRoot).replace("${SQUAD_VERSION}", squadVersion);
  const pkg = JSON.parse(fs.readFileSync(path.join(dir, "package.json"), "utf8"));
  console.log(`${dir}: ${pkg.name} ${pkg.version} (floor ${floor})`);
  if (pkg.name !== name || !semver.gte(pkg.version, floor)) bad = 1;
}
process.exit(bad);
JS
}
check "the overlaid npm packages are at or above their floors" npm_package_floors

check "npm and Squad still run after the overlay, and the Squad bundle is root-owned and read-only again" \
  as_squad "set -euo pipefail; npm --version; squad --version; d=/opt/squad-$want_squad; [ -z \"\$(find \"\$d\" ! -user root -print -quit)\" ]; [ -z \"\$(find \"\$d\" ! -type l -perm /222 -print -quit)\" ]"

check "gpg, ssh and the build-time helpers are gone; apt keeps gpgv" \
  as_root "set -euo pipefail; for c in gpg ssh; do if command -v \"\$c\"; then echo \"\$c is still installed\" >&2; exit 1; fi; done; command -v gpgv; [ ! -e /tmp/squad-build ]"

check "runtime users exist and the entrypoint runs as root before its own drop" \
  as_root "set -euo pipefail; id squad; id squad-identity; if id -nG squad-identity | tr ' ' '\n' | grep -qx squad; then echo 'squad-identity is in group squad' >&2; exit 1; fi; [ \"\$(id -u)\" = 0 ]; [ -x /usr/local/bin/squad-on-aca ]"

check "every shipped script, catalog and telemetry lock is unwritable by the squad user" \
  as_squad "set -e; n=0; for f in /usr/local/bin/squad-on-aca /usr/local/lib/squad-on-aca /usr/local/lib/squad-on-aca/* /usr/local/lib/squad-on-aca/telemetry/*; do n=\$((n+1)); if [ -w \"\$f\" ]; then echo \"writable: \$f\"; exit 1; fi; done; [ -f /usr/local/lib/squad-on-aca/sandbox-classes.json ]; echo \"checked \$n paths\""

# The telemetry smoke, exactly as worker/entrypoint.sh runs it: the committed
# lock through `npm ci` from the image's configured registry, then the
# heredoc script itself, exporting to a local OTLP/HTTP receiver.
sed -n "/cat > telemetry-smoke.mjs <<'NODE'/,/^NODE\$/p" "$entrypoint" | sed '1d;$d' > "$work/telemetry-smoke.mjs"
if ! grep -q 'new NodeSDK' "$work/telemetry-smoke.mjs"; then
  echo "FAIL: could not extract the telemetry-smoke script from worker/entrypoint.sh"
  exit 1
fi
cat > "$work/collector.js" <<'NODE'
const http = require('http');
const fs = require('fs');
const [port, out] = process.argv.slice(2);
http.createServer((req, res) => {
  let size = 0;
  req.on('data', chunk => { size += chunk.length; });
  req.on('end', () => {
    fs.appendFileSync(out, `${req.method} ${req.url} ${req.headers['content-type'] || ''} key=${req.headers['x-otlp-api-key'] || ''} bytes=${size}\n`);
    res.writeHead(200, { 'content-type': 'application/x-protobuf' });
    res.end();
  });
}).listen(Number(port), '127.0.0.1');
NODE
port=4318
node "$work/collector.js" "$port" "$work/received.log" &
collector_pid=$!
for _ in $(seq 1 50); do
  (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break
  sleep 0.1
done
chmod 0644 "$work/telemetry-smoke.mjs"

telemetry_run() {
  docker run --rm --user squad --network host \
    -e ASPIRE_OTLP_HTTP_ENDPOINT="http://127.0.0.1:$port" \
    -e OTEL_EXPORTER_OTLP_HEADERS="x-otlp-api-key=ci-image-smoke" \
    -e SESSION_NAME=ci-image-smoke \
    -v "$work/telemetry-smoke.mjs:/smoke/telemetry-smoke.mjs:ro" \
    --entrypoint bash "$image" -c '
      set -euo pipefail
      cd "$(mktemp -d)"
      cp /usr/local/lib/squad-on-aca/telemetry/package.json /usr/local/lib/squad-on-aca/telemetry/package-lock.json .
      npm ci --ignore-scripts --no-audit --no-fund
      cp /smoke/telemetry-smoke.mjs .
      node telemetry-smoke.mjs'
}
check "telemetry-smoke installs the committed lock with npm ci and runs" telemetry_run

received() {
  cat "$work/received.log"
  for path in /v1/traces /v1/metrics /v1/logs; do
    grep -E "^POST $path application/x-protobuf key=ci-image-smoke bytes=[1-9]" "$work/received.log" >/dev/null \
      || { echo "no authenticated protobuf POST to $path"; return 1; }
  done
}
check "the OTLP receiver got traces, metrics and logs with the configured header" received
sed 's/^/    received: /' "$work/received.log" 2>/dev/null || true

if [[ "$fails" -ne 0 ]]; then
  echo "Image smoke: $fails check(s) failed for $image"
  exit 1
fi
echo "Image smoke: all checks passed for $image"
