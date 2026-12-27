#!/usr/bin/env python3
"""Pin the build settings a benchmark measures, whatever the host's cargo config says.

    scripts/bench-env.py [VAR=value ...] -- CMD [ARG ...]

Prints VAR=value lines for `env`: the settings the workspace's own Cargo.toml asks for, for the
profile CMD builds with. A host's ~/.cargo/config.toml beats the manifest's [profile] and an
environment variable beats both, so a host in low-disk mode (scripts/cloud-env-setup.sh:
incremental off, no debuginfo) would otherwise time another build without a word. So would a
shell with CI set: cargo (1.100) then turns incremental off.

The arguments before `--` are the variant being measured: they win over a pin, and so does a
variable that is already set, which is not printed again.

Not pinned, because no variable can restore the manifest's value: [profile.*.package] and
[profile.*.build-override] tables, linkers, rustflags and a rustc wrapper in the host's config.
Nor are its [profile.test] and [profile.bench], which cargo uses for test and bench targets: a pin
there would beat a variant's CARGO_PROFILE_DEV_* setting.
A key other than debug and incremental that the manifest leaves out isn't pinned either: naming
cargo's default isn't the same as leaving it out (scripts/bench-variants.sh).
"""

import os
import re
import subprocess
import sys

BUILT_IN_PARENT = {"test": "dev", "bench": "release"}


def profile_of(cmd):
    """The cargo profile a command line builds with. nextest's own --profile isn't one."""
    if m := re.search(r"--cargo-profile[= ]([\w-]+)", cmd):
        return m[1]
    if re.search(r"(^|\s)(--release|-r)(\s|$)", cmd):
        return "release"
    nextest = re.search(r"\bnextest\b|\bcargo (\+\S+ )?tc?\b", cmd)
    if not nextest and (m := re.search(r"--profile[= ]([\w-]+)", cmd)):
        return m[1]
    return "release" if re.search(r"\bcargo (\+\S+ )?bench\b", cmd) else "dev"


def settings(manifest, name):
    """The profile's plain keys, its parents' included, with debug and incremental filled in."""
    profiles = manifest.get("profile", {})
    chain = [name]
    while chain[-1] not in ("dev", "release"):
        at = chain[-1]
        parent = BUILT_IN_PARENT.get(at) or profiles.get(at, {}).get("inherits")
        if parent is None or parent in chain:
            sys.exit(f"bench-env: Cargo.toml has no usable profile `{at}`")
        chain.append(parent)
    dev = chain[-1] == "dev"
    out = {"debug": dev, "incremental": dev}
    for p in reversed(chain):
        out |= {k: v for k, v in profiles.get(p, {}).items() if not isinstance(v, dict)}
    out.pop("inherits", None)
    return out


def text(value):
    return str(value).lower() if isinstance(value, bool) else str(value)


def pins(manifest, cmd, given):
    """The variables to add to `given` (what the caller and the variant already set)."""
    name = profile_of(cmd)
    prefix = f"CARGO_PROFILE_{name.upper().replace('-', '_')}_"
    want = {prefix + k.upper().replace("-", "_"): text(v) for k, v in settings(manifest, name).items()}
    # `build.incremental` in a config beats every profile, the variant's variable included; only
    # CARGO_INCREMENTAL beats it.
    incremental = given.get(prefix + "INCREMENTAL", want.pop(prefix + "INCREMENTAL"))
    incremental = given.get("CARGO_BUILD_INCREMENTAL", incremental)
    want["CARGO_INCREMENTAL"] = "1" if incremental == "true" else "0"
    want["CARGO_BUILD_JOBS"] = "default"
    return {k: v for k, v in sorted(want.items()) if k not in given}


def main(args):
    if "--" not in args or args[-1] == "--":
        sys.exit("usage: bench-env.py [VAR=value ...] -- CMD [ARG ...]")
    try:
        import tomllib
    except ImportError:
        sys.exit("bench-env: needs Python 3.11 or newer (tomllib)")
    split = args.index("--")
    variant = dict(a.partition("=")[::2] for a in args[:split])
    locate = ["cargo", "locate-project", "--workspace", "--message-format", "plain"]
    path = subprocess.run(locate, check=True, stdout=subprocess.PIPE, text=True).stdout.strip()
    with open(path, "rb") as f:
        manifest = tomllib.load(f)
    for k, v in pins(manifest, " ".join(args[split + 1 :]), {**os.environ, **variant}).items():
        print(f"{k}={v}")


if __name__ == "__main__":
    main(sys.argv[1:])
