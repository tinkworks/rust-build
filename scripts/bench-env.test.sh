#!/usr/bin/env bash
# Tests for bench-env.py: which settings it pins, and, with the real cargo on a one-line crate, that
# a host config in low-disk mode doesn't change the build that bench-build.sh and bench-variants.sh time.
# shellcheck disable=SC2016 # $RANDOM is for the script under test.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
toolchain=$(sed -n 's/^channel = "\(.*\)"/\1/p' "$root/rust-toolchain.toml")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Nothing from the caller's shell: a job may set CARGO_INCREMENTAL or a profile.
for v in $(compgen -e); do
  case $v in CARGO_INCREMENTAL | CARGO_BUILD_* | CARGO_PROFILE_* | CARGO_TARGET_* | RUSTFLAGS | CARGO_ENCODED_RUSTFLAGS | RUSTC_WRAPPER | RUSTC_WORKSPACE_WRAPPER) unset "$v" ;; esac
done
export RUSTUP_TOOLCHAIN=${RUSTUP_TOOLCHAIN:-$toolchain} RUSTUP_HOME=${RUSTUP_HOME:-$HOME/.rustup}
fails=0

same() { # same <description> <got> <want>
  if [[ $2 == "$3" ]]; then
    echo "ok   $1"
  else
    echo "FAIL $1"$'\n'"--- got"$'\n'"$2"$'\n'"--- want"$'\n'"$3"
    fails=$((fails + 1))
  fi
}

mkdir -p "$work/ws/src" "$work/home" "$work/empty-home"
cd "$work/ws"
cat >Cargo.toml <<'T'
[package]
name = "probe"
version = "0.0.0"
edition = "2024"
[profile.dev]
debug = "line-tables-only"
codegen-units = 16
[profile.dev.package."*"]
debug = false
[profile.ci]
inherits = "dev"
debug = false
incremental = false
T
echo 'pub fn probe() {}' >src/lib.rs
echo '// leaf' >src/leaf.rs
echo target >.gitignore
git init -q
git add .
git -c user.name=t -c user.email=t@example.invalid commit -q -m t

pins() { "$here/bench-env.py" "$@" | paste -sd' ' -; }
dev='CARGO_BUILD_JOBS=default CARGO_INCREMENTAL=1 CARGO_PROFILE_DEV_CODEGEN_UNITS=16 CARGO_PROFILE_DEV_DEBUG=line-tables-only'
ci='CARGO_BUILD_JOBS=default CARGO_INCREMENTAL=0 CARGO_PROFILE_CI_CODEGEN_UNITS=16 CARGO_PROFILE_CI_DEBUG=false'
same "dev is what the manifest says" "$(pins -- cargo test --no-run)" "$dev"
same "a custom profile inherits" "$(pins -- cargo test --profile ci)" "$ci"
same "nextest: --cargo-profile is cargo's" "$(pins -- 'cargo nextest run --cargo-profile ci --profile x')" "$ci"
same "nextest: --profile is its own" "$(pins -- cargo t --profile ci)" "$dev"
same "release has cargo's debug and incremental" "$(pins -- cargo build --release)" \
  'CARGO_BUILD_JOBS=default CARGO_INCREMENTAL=0 CARGO_PROFILE_RELEASE_DEBUG=false'
same "the variant wins" "$(pins CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_DEV_INCREMENTAL=false -- cargo test)" \
  'CARGO_BUILD_JOBS=default CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_CODEGEN_UNITS=16'
same "a variable already set wins" "$(CARGO_BUILD_JOBS=3 CARGO_INCREMENTAL=0 pins -- cargo test)" \
  'CARGO_PROFILE_DEV_CODEGEN_UNITS=16 CARGO_PROFILE_DEV_DEBUG=line-tables-only'
status=0
"$here/bench-env.py" -- cargo test --profile nope >/dev/null 2>&1 || status=$?
same "an unknown profile is an error" "$status" 1

# What cloud-env-setup.sh writes on a small VM. The command under test logs the rustc flags that
# differ between the two builds.
printf '[build]\nincremental = false\njobs = 1\n[profile.dev]\ndebug = 0\n' >"$work/home/config.toml"
cat >"$work/build" <<'B'
#!/usr/bin/env bash
cargo build --offline -v 2>&1 | grep -oE -e '-C (debuginfo|codegen-units)=[^ ]+|-C incremental' | sort | paste -sd' ' - >>"$FLAGS"
B
chmod +x "$work/build"
want='-C codegen-units=16 -C debuginfo=line-tables-only -C incremental'
export FLAGS=$work/flags
# An empty home, not the caller's, and no CI variable: cargo turns incremental off when it is set.
env -u CI CARGO_HOME="$work/empty-home" "$work/build"
same "cargo without a host config" "$(cat "$FLAGS")" "$want"
export CARGO_HOME=$work/home
rm -rf target "$FLAGS"
"$work/build"
same "the host config changes a plain build" "$(cat "$FLAGS")" "-C codegen-units=16"

# hyperfine stands in as a program that writes one timing: this is about settings, not times.
mkdir "$work/bin"
cat >"$work/bin/hyperfine" <<'H'
#!/usr/bin/env bash
while (($#)); do
  [[ $1 == --export-json ]] && echo '{"results":[{"measurements":[{"time_wall_clock":{"value":1.0}}]}]}' >"$2"
  shift
done
H
chmod +x "$work/bin/hyperfine"
export PATH="$work/bin:$PATH"
rm -rf target "$FLAGS"
BENCH_TARGET_DIR=$work OUT=$work/build-out LEAF_FILE=src/leaf.rs CORE_FILE=src/lib.rs CLEAN_RUNS=1 \
  "$here/bench-build.sh" base -- "$work/build" >/dev/null
same "bench-build.sh builds as the manifest says" "$(cat "$FLAGS")" "$want"
same "bench-build.sh records the settings" "$(grep '^settings' "$work/build-out/base/host.txt")" "settings: $dev"
rm -f "$FLAGS"
CI=true OUT=$work/variants-out "$here/bench-variants.sh" -r 1 -n 1 -- "$work/build" -- RB_DEFAULT=1 CARGO_PROFILE_DEV_INCREMENTAL=false >/dev/null
same "bench-variants.sh: the default, then a variant, with CI set" "$(cat "$FLAGS")" \
  "$want"$'\n''-C codegen-units=16 -C debuginfo=line-tables-only'
rm -f "$FLAGS"
CARGO_BUILD_JOBS=1 CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_CODEGEN_UNITS=16 CARGO_PROFILE_DEV_DEBUG=line-tables-only \
  OUT=$work/variants-out "$here/bench-variants.sh" -r 1 -n 1 -- "$work/build" -- RB_DEFAULT=1 RB_OTHER=1 >/dev/null
same "bench-variants.sh: nothing left to pin" "$(sort -u "$FLAGS")" "-C codegen-units=16 -C debuginfo=line-tables-only"
rm -f "$FLAGS"
CARGO_BUILD_JOBS=1 CARGO_INCREMENTAL=0 CARGO_PROFILE_DEV_CODEGEN_UNITS=16 CARGO_PROFILE_DEV_DEBUG=line-tables-only \
  BENCH_TARGET_DIR=$work OUT=$work/build-out LEAF_FILE=src/leaf.rs CORE_FILE=src/lib.rs CLEAN_RUNS=1 \
  "$here/bench-build.sh" set RB_DEFAULT=1 -- "$work/build" >/dev/null
same "bench-build.sh: nothing left to pin" "$(cat "$FLAGS")" "-C codegen-units=16 -C debuginfo=line-tables-only"

if ((fails)); then
  echo "$fails failed" >&2
  exit 1
fi
