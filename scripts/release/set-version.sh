#!/usr/bin/env bash
# Set the release version in the current directory's manifests. Usage: set-version.sh X.Y.Z[-pre]
# Rewrites [workspace.package] version and the exact `=X.Y.Z` pins on internal path dependencies
# in Cargo.toml (crates.io resolves a published crate's internal deps by those pins).
# Also [package] version in desktop/Cargo.toml when it exists, and this repository's crates in its lockfile. # strip:desktop
# Called by green.sh after a release, and by hand to raise main's version (README "Releases"); checks its own work.
# Root Cargo.lock isn't changed here: `cargo update --workspace --offline` does that.
set -euo pipefail
new="${1:?usage: set-version.sh X.Y.Z[-pre]}"
[[ "$new" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z][0-9A-Za-z.-]*)?$ ]] || { echo "version must be X.Y.Z[-pre]" >&2; exit 2; }

perl -0pi -e 's/(\[workspace\.package\]\nversion = )"[^"]*"/${1}"'"$new"'"/' Cargo.toml
perl -pi -e 's/^(\S+ = \{ path = "[^"]+", version = )"=[^"]*"/${1}"='"$new"'"/' Cargo.toml
# strip:desktop begin
if [[ -f desktop/Cargo.toml ]]; then
  old=$(sed -n '/^\[package\]/,/^\[[^p]/s/^version = "\(.*\)"$/\1/p' desktop/Cargo.toml)
  perl -0pi -e 's/(\[package\][^\[]*?\nversion = )"[^"]*"/${1}"'"$new"'"/' desktop/Cargo.toml
  # The packages with a path and no registry: those without a `source`.
  if [[ -f desktop/Cargo.lock ]]; then
    perl -0pi -e 's/(\[\[package\]\]\nname = "[^"]+"\nversion = )"\Q'"$old"'\E"\n(?!source)/${1}"'"$new"'"\n/g' desktop/Cargo.lock
  fi
fi
# strip:desktop end

python3 - "$new" <<'PY'
import os, sys, tomllib
new = sys.argv[1]
ws = tomllib.load(open("Cargo.toml", "rb"))["workspace"]
errs = []
if ws["package"]["version"] != new:
    errs.append(f"workspace.package.version is {ws['package']['version']}")
for name, dep in ws.get("dependencies", {}).items():
    if isinstance(dep, dict) and "path" in dep and dep.get("version") != f"={new}":
        errs.append(f"{name}: internal dependency needs version = \"={new}\" (got {dep.get('version')!r})")
# strip:desktop begin
if os.path.exists("desktop/Cargo.toml"):
    got = tomllib.load(open("desktop/Cargo.toml", "rb"))["package"]["version"]
    if got != new:
        errs.append(f"desktop/Cargo.toml version is {got}")
# strip:desktop end
if errs:
    sys.exit("set-version.sh:\n  " + "\n  ".join(errs))
PY
