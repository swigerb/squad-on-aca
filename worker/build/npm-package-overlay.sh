#!/bin/sh
# npm-package-overlay.sh <installed-dir> <name> <version> <sha512-hex>
#
# Replace ONE npm package directory inside an already-installed tree (npm's own
# node_modules, or the Squad release bundle's) with a newer release, for a
# security fix the tree's owner has not shipped yet. Build-time only.
#
# * <installed-dir>/package.json must exist and name <name>; otherwise the
#   build fails rather than guessing where the package moved to.
# * If the installed version is already >= <version>, nothing happens: a newer
#   upstream release that carries the fix makes this a no-op, never a downgrade.
# * The registry tarball is downloaded to a file and checked against
#   <sha512-hex> (the hex form of the registry's sha512 "integrity") BEFORE
#   anything is extracted.
# * The package's own nested node_modules (if any) is carried over. After the
#   swap, every runtime dependency range of the new version must be satisfied
#   by what Node would resolve from that directory, AND every package in the
#   tree that resolves <name> to this directory must accept <version>;
#   otherwise the build fails.
set -eu

me="npm-package-overlay"
[ "$#" -eq 4 ] || { echo "usage: $me.sh <installed-dir> <name> <version> <sha512-hex>" >&2; exit 64; }
dir="$1" name="$2" want="$3" sha="$4"

case "$sha" in
  *[!0-9a-f]*|"") echo "$me: FATAL: sha512 must be lowercase hex" >&2; exit 64 ;;
esac
[ "${#sha}" -eq 128 ] || { echo "$me: FATAL: sha512 must be 128 hex characters" >&2; exit 64; }
[ -f "$dir/package.json" ] || { echo "$me: FATAL: $dir/package.json not found; refusing to guess where $name lives" >&2; exit 1; }

pkg_field() {
  node -e 'const p = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.stdout.write(String(p[process.argv[2]] ?? ""));' "$1/package.json" "$2"
}

have_name="$(pkg_field "$dir" name)"
[ "$have_name" = "$name" ] || { echo "$me: FATAL: $dir is '$have_name', not '$name'" >&2; exit 1; }
have="$(pkg_field "$dir" version)"
newest="$(printf '%s\n%s\n' "$have" "$want" | sort -V | tail -n 1)"
if [ "$newest" = "$have" ]; then
  echo "$me: $name $have at $dir is already >= $want; leaving it"
  exit 0
fi
echo "$me: $name $have -> $want at $dir"

parent="$(dirname "$dir")"
work="$(mktemp -d)"
stage="$(mktemp -d "$parent/.$me.XXXXXX")"
trap 'rm -rf "$work" "$stage"' EXIT
tgz="$work/package.tgz"

curl -fsSL --retry 5 --retry-delay 5 -o "$tgz" "https://registry.npmjs.org/$name/-/${name##*/}-$want.tgz"
echo "$sha  $tgz" | sha512sum -c -
tar -xzf "$tgz" -C "$stage" --strip-components=1 --no-same-owner

[ "$(pkg_field "$stage" name)" = "$name" ] || { echo "$me: FATAL: tarball is not $name" >&2; exit 1; }
[ "$(pkg_field "$stage" version)" = "$want" ] || { echo "$me: FATAL: tarball is not version $want" >&2; exit 1; }
if [ -d "$dir/node_modules" ]; then
  [ ! -e "$stage/node_modules" ] || { echo "$me: FATAL: $name $want bundles its own node_modules" >&2; exit 1; }
  mv "$dir/node_modules" "$stage/node_modules"
fi
chmod -R u+rwX,go+rX,go-w "$stage"
rm -rf "$dir"
mv "$stage" "$dir"

semver="$(npm root -g)/npm/node_modules/semver"
node -e '
const fs = require("fs"), path = require("path");
const [dirArg, semverDir, name, want] = process.argv.slice(1);
const dir = path.resolve(dirArg);
const semver = require(semverDir);
const read = (p) => JSON.parse(fs.readFileSync(p, "utf8"));
const ranges = (pkg) => ({ ...(pkg.optionalDependencies || {}), ...(pkg.dependencies || {}) });
// Node resolution: <d>/node_modules/<dep> for <from> and every ancestor that is
// not itself a node_modules directory.
const resolve = (from, dep) => {
  for (let d = from; ; d = path.dirname(d)) {
    if (path.basename(d) !== "node_modules") {
      const p = path.join(d, "node_modules", dep);
      if (fs.existsSync(path.join(p, "package.json"))) return p;
    }
    if (path.dirname(d) === d) return null;
  }
};
let bad = 0;
const complain = (msg) => { console.error(`npm-package-overlay: FATAL: ${msg}`); bad = 1; };

// 1. Everything the new version requires resolves to a version it accepts.
for (const [dep, range] of Object.entries(ranges(read(path.join(dir, "package.json"))))) {
  const p = resolve(dir, dep);
  const found = p && read(path.join(p, "package.json")).version;
  if (!found || !semver.satisfies(found, range)) complain(`${name}@${want} requires ${dep}@${range}, resolved ${found || "nothing"}`);
}

// 2. Every package that resolves <name> to this directory accepts the new version.
const marker = `${path.sep}node_modules${path.sep}`;
const owner = path.dirname(dir.slice(0, dir.lastIndexOf(marker) + marker.length - 1));
let dependents = 0;
const visit = (pkgDir) => {
  const manifest = path.join(pkgDir, "package.json");
  if (fs.existsSync(manifest)) {
    const range = ranges(read(manifest))[name];
    if (range !== undefined && resolve(pkgDir, name) === dir) {
      dependents++;
      if (!semver.satisfies(want, range)) complain(`${path.relative(owner, pkgDir) || "."} requires ${name}@${range}, which ${want} does not satisfy`);
    }
  }
  const sub = path.join(pkgDir, "node_modules");
  if (!fs.existsSync(sub)) return;
  for (const entry of fs.readdirSync(sub)) {
    const full = path.join(sub, entry);
    if (entry.startsWith(".") || fs.lstatSync(full).isSymbolicLink()) continue;
    if (entry.startsWith("@")) for (const scoped of fs.readdirSync(full)) visit(path.join(full, scoped));
    else visit(full);
  }
};
visit(owner);
if (!bad) console.log(`npm-package-overlay: ${dependents} package(s) under ${owner} resolve ${name} here; all accept ${want}`);
process.exit(bad);
' "$dir" "$semver" "$name" "$want"
echo "$me: $name $want installed at $dir"