# shellcheck shell=bash
# Source this before measuring: the settings simee's own manifest asks for, whatever the host's
# ~/.cargo/config.toml says. A config file beats a manifest's [profile], so a host in "low-disk mode"
# (incremental = false, jobs = 2, debug = 0) silently measures a different build. Found on the
# measuring VM: its first numbers were 2x a clean build's time and an edit cost 55% of a clean build.
export RUSTUP_TOOLCHAIN=${RUSTUP_TOOLCHAIN:-1.100.1}
export CARGO_BUILD_JOBS=${CARGO_BUILD_JOBS:-$(nproc)}
export CARGO_INCREMENTAL=1
export CARGO_PROFILE_DEV_DEBUG=line-tables-only
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-/root/rb-target}
