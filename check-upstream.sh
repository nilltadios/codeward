#!/usr/bin/env bash
# Compares what this app is built on with the newest upstream versions:
#
#   ./check-upstream.sh
#
# - Official Proton Authenticator: the version in Proton's update feed against
#   APP_VERSION (which this app sends to Proton; Proton refuses old versions
#   with error 5003).
# - Proton's Rust core (proton-authenticator) and libcosmic: Cargo.lock pins
#   against each repository's HEAD.
# - Rust toolchain: rust-toolchain.toml, flatpak/dev.nilltadios.Codeward.yml,
#   and rustc against the latest stable release on static.rust-lang.org.
# - Direct crates.io dependencies: Cargo.toml / Cargo.lock against crates.io
#   latest stable releases (noting rand_core 0.6 pinned for pgp).
#
# Exits 1 when the official app, a git pin, Rust, or an unpinned direct crate
# is behind upstream or mismatched.
set -euo pipefail

project_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
cd "$project_dir"
status=0

ours="$(sed -n 's/^pub const APP_VERSION: &str = "linux-authenticator@\(.*\)";/\1/p' src/proton/api.rs)"
feed="https://proton.me/download/authenticator/linux/latest.json"
if official="$(curl -fsS --max-time 20 "$feed" | sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' | head -1)" \
    && [[ -n "$official" ]]; then
    if [[ "$official" == "$ours" ]]; then
        echo "Official app:  $official, matches APP_VERSION"
    else
        echo "Official app:  $official, but APP_VERSION is $ours. Port the changes, then raise"
        echo "               APP_VERSION and USER_AGENT in src/proton/api.rs and docs/proton-sync.md."
        status=1
    fi
else
    echo "Official app:  could not read $feed"
    status=1
fi

# Prints the pinned commit and upstream HEAD of a git dependency in Cargo.lock.
check_pin() {
    local label="$1" crate="$2" url="$3" pinned head
    pinned="$(rg -A2 "^name = \"$crate\"$" Cargo.lock | sed -n 's/^source = "git+.*#\([0-9a-f]*\)"/\1/p' | head -1)"
    if ! head="$(git ls-remote "$url" HEAD | cut -f1)" || [[ -z "$head" ]]; then
        echo "$label could not reach $url"
        status=1
    elif [[ "$pinned" == "$head" ]]; then
        echo "$label ${pinned:0:7}, up to date"
    else
        echo "$label ${pinned:0:7} pinned, upstream at ${head:0:7}. Update with: cargo update -p $crate"
        status=1
    fi
}
check_pin "Proton core:  " proton-authenticator https://github.com/protonpass/proton-pass-common.git
check_pin "libcosmic:    " libcosmic https://github.com/pop-os/libcosmic.git

# The reference checkout, if present, shows which upstream commits touch the core.
core="vendor-ref/proton-pass-common"
pinned="$(rg -A2 '^name = "proton-authenticator"$' Cargo.lock | sed -n 's/^source = "git+.*#\([0-9a-f]*\)"/\1/p' | head -1)"
if [[ -d "$core/.git" ]] && git -C "$core" fetch --quiet origin 2>/dev/null; then
    changes="$(git -C "$core" log --oneline "$pinned..origin/HEAD" -- proton-authenticator 2>/dev/null || true)"
    if [[ -n "$changes" ]]; then
        echo "               Commits touching proton-authenticator since the pin:"
        sed 's/^/                 /' <<<"$changes"
    fi
fi

# Check Rust toolchain (rust-toolchain.toml, Flatpak manifest, rustc) and direct crates.
python3 - <<'PY' || status=1
import json
import pathlib
import re
import subprocess
import sys
import tomllib
import urllib.request

ROOT = pathlib.Path.cwd()
UA = {"User-Agent": "codeward-upstream-check/1"}
rc = 0

# Direct crates intentionally held on an older major/minor line for ecosystem compatibility.
INTENTIONAL_PINS = {
    "rand_core": ("0.6", "required by pgp 0.22 message builder"),
}


def cmd(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def fetch_json(url):
    req = urllib.request.Request(url, headers=UA)
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read())


def fetch_text(url):
    req = urllib.request.Request(url, headers=UA)
    with urllib.request.urlopen(req, timeout=20) as resp:
        return resp.read().decode()


stable_toml = tomllib.loads(fetch_text("https://static.rust-lang.org/dist/channel-rust-stable.toml"))
rust_latest_full = stable_toml["pkg"]["rust"]["version"]
rust_latest_num = rust_latest_full.split()[0]
toolchain_ver = tomllib.loads((ROOT / "rust-toolchain.toml").read_text())["toolchain"]["channel"]
manifest_text = (ROOT / "flatpak" / "dev.nilltadios.Codeward.yml").read_text()
m_fp = re.search(r"rust-([0-9.]+)-x86_64-unknown-linux-gnu\.tar\.xz", manifest_text)
fp_ver = m_fp.group(1) if m_fp else ""
rustc_ver = cmd("rustc", "--version")
rust_ok = (toolchain_ver == rust_latest_num) and (fp_ver == toolchain_ver) and (f"rustc {toolchain_ver} " in rustc_ver)
if rust_ok:
    print(f"Rust:          {toolchain_ver} (Flatpak={fp_ver}), up to date")
else:
    print(f"Rust:          toolchain={toolchain_ver}, Flatpak={fp_ver}, latest={rust_latest_num} (UPDATE)")
    rc = 1

manifest = tomllib.loads((ROOT / "Cargo.toml").read_text())
declared = {}
for section in ("dependencies", "dev-dependencies"):
    for name, spec in manifest.get(section, {}).items():
        if isinstance(spec, str):
            declared[name] = spec
        elif isinstance(spec, dict) and "version" in spec:
            declared[name] = spec["version"]

meta = json.loads(cmd("cargo", "metadata", "--locked", "--all-features", "--format-version=1"))
pkgs = {p["id"]: p for p in meta["packages"]}
root_node = next(n for n in meta["resolve"]["nodes"] if n["id"] == meta["resolve"]["root"])
locked_by_name = {pkgs[dep["pkg"]]["name"]: pkgs[dep["pkg"]]["version"] for dep in root_node["deps"]}

outdated_crates = []
for name, req in sorted(declared.items()):
    locked = locked_by_name.get(name, "")
    data = fetch_json(f"https://crates.io/api/v1/crates/{name}")
    latest = data["crate"].get("max_stable_version") or data["crate"]["max_version"]
    if name in INTENTIONAL_PINS and req == INTENTIONAL_PINS[name][0]:
        # Still check for newer patches within the intentionally pinned line.
        prefix = req + "."
        same_line = [v["num"] for v in data.get("versions", []) if not v.get("yanked") and v["num"].startswith(prefix) and "-" not in v["num"]]
        latest_line = same_line[0] if same_line else locked
        if locked != latest_line:
            outdated_crates.append(f"{name} {locked} -> {latest_line} (line {req})")
            rc = 1
        continue
    if locked != latest:
        outdated_crates.append(f"{name} {locked} -> {latest} (req {req})")
        rc = 1

if not outdated_crates:
    pinned_notes = ", ".join(f"{k} {v[0]} ({v[1]})" for k, v in INTENTIONAL_PINS.items())
    print(f"Crates:        all {len(declared)} direct crates up to date (intentional pins: {pinned_notes})")
else:
    print("Crates:        outdated direct crates:")
    for item in outdated_crates:
        print(f"                 {item}")

sys.exit(rc)
PY

exit "$status"
