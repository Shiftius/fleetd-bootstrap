#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
umask 077

arch=${1:?Pass amd64 or arm64}
output=$(realpath -- "${2:?Pass the artifact directory}")
case "$arch" in
    amd64) suffix=x64; machine=0x8664 ;;
    arm64) suffix=arm64; machine=0xaa64 ;;
    *) printf 'Unsupported Windows package architecture.\n' >&2; exit 2 ;;
esac

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir -p -- "$output"
builder=fleetctl_v4.95.0_linux_amd64.tar.gz
builder_sha=aa887d5c127b2a6a63882d46a7fd3bf2a489bef63e70edecd83e8a3eb9e3b155
curl -fsSL --proto '=https' --proto-redir '=https' --max-time 120 \
    "https://github.com/fleetdm/fleet/releases/download/fleet-v4.95.0/$builder" -o "$work/$builder"
(cd -- "$work" && printf '%s  %s\n' "$builder_sha" "$builder" | sha256sum -c -)
tar -xf "$work/$builder" -C "$work"
fleetctl="$work/${builder%.tar.gz}/fleetctl"
wix='fleetdm/wix@sha256:36d6fb16ff508b225586d82c2aa14f7ebc0dc9ed48120fb9f86b7f7ca79d45f2'
docker pull --platform linux/amd64 "$wix"
docker tag "$wix" fleetdm/wix:latest

msi="fleetd-configless-windows-1.65.0-$suffix.msi"
# WiX needs the upstream builder's 0755 payload directory. This build has no credentials.
(umask 022; cd -- "$work" && "$fleetctl" package --type=msi --arch="$arch" --fleet-url=dummy \
    --enroll-secret=dummy --disable-updates --disable-open-folder --outfile="$msi")
msiinfo export "$work/$msi" Property | awk -F '\t' '
    { sub(/\r$/, "") }
    $1 == "FLEET_URL" { url = $2 }
    $1 == "FLEET_SECRET" { secret = $2 }
    $1 == "ProductVersion" { version = $2 }
    END {
        url_ok = (url == "" || url == "dummy")
        secret_ok = (secret == "" || secret == "dummy")
        version_ok = (version ~ /^1[.]65[.]0([.]0)?$/)
        if (!url_ok || !secret_ok || !version_ok) {
            printf "MSI property check failed: configless URL=%d; configless secret=%d; expected product version=%d\n", url_ok, secret_ok, version_ok > "/dev/stderr"
            exit 1
        }
    }'

mkdir -- "$work/payload"
msiextract -C "$work/payload" "$work/$msi" >/dev/null
python3 - "$work/payload" "$machine" <<'PY'
import pathlib
import struct
import sys

root = pathlib.Path(sys.argv[1])
machine = int(sys.argv[2], 0)
for name in ("orbit.exe", "osqueryd.exe"):
    binaries = list(root.rglob(name))
    if not binaries:
        raise SystemExit(f"Missing {name}")
    for binary in binaries:
        with binary.open("rb") as stream:
            assert stream.read(2) == b"MZ"
            stream.seek(0x3C)
            stream.seek(struct.unpack("<I", stream.read(4))[0])
            assert stream.read(4) == b"PE\0\0"
            assert struct.unpack("<H", stream.read(2))[0] == machine
for name in ("secret.txt", "secret-orbit-node-key.txt", "fleet.pem", "update.pem"):
    if any(root.rglob(name)):
        raise SystemExit(f"Unexpected credential or custom trust payload: {name}")
print("Verified placeholder-only properties, native executable architecture, and no enrolled state.")
PY

install -m 0644 -- "$work/$msi" "$output/$msi"
(cd -- "$output" && sha256sum "$msi" > "$msi.sha256")
