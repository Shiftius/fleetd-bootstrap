#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set +x
set -euo pipefail
umask 077

usage() {
    printf '%s\n' 'Usage: bash install.sh ID HTTPS_ORIGIN deb|rpm [--enable-scripts] [--enable-auto-updates]' \
        'Run from a trusted checkout on the target host. Provide the enrollment secret on stdin.'
}
if [[ ${1:-} == --help ]]; then usage; exit 0; fi
if [[ $# -lt 3 ]]; then usage >&2; exit 2; fi
id=$1 origin=$2 format=$3
shift 3
for option do
    case $option in
        --enable-scripts|--enable-auto-updates) ;;
        *) usage >&2; exit 2 ;;
    esac
done

release=https://github.com/Shiftius/fleetd-bootstrap/releases/download/fleetd-configless-1.64.0
case "$format:$(uname -m)" in
    deb:x86_64)
        package=fleet-osquery_1.64.0_amd64.deb
        sha256=f79433793bbf3fd1284d1739933d0d3012e768256fb79fa4c4a8ecd7f7cbaf0e
        ;;
    deb:aarch64)
        package=fleet-osquery_1.64.0_arm64.deb
        sha256=0b9a2a37ce18b7f69d847053b2582248a56fbfc518e1824cfd27257d07de9fd4
        ;;
    rpm:x86_64)
        package=fleet-osquery-1.64.0.x86_64.rpm
        sha256=72c869cb724c98b228ac5712e6077efdca3760d9f13af466449e20fbf03d90be
        ;;
    rpm:aarch64)
        package=fleet-osquery-1.64.0.aarch64.rpm
        sha256=fbe37b6db0d8d62b41cbb6c98ff3aa7ddd0e4a4ffc63c6aa42d71b579a66f194
        ;;
    *) printf 'Unsupported package type or architecture.\n' >&2; exit 2 ;;
esac

helper=$(dirname -- "${BASH_SOURCE[0]}")/fleetd-bootstrap.sh
[[ -f $helper ]] || { printf 'Install from a reviewed checkout containing fleetd-bootstrap.sh.\n' >&2; exit 2; }
stage=$(mktemp -d)
trap 'rm -f -- "$stage/$package"; rmdir -- "$stage"' EXIT
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --max-time 120 --output "$stage/$package" "$release/$package" < /dev/null

# The helper verifies these bytes before unpacking or reading the enrollment input.
/bin/bash "$helper" install "$id" "$origin" "$stage/$package" "$sha256" "$@"
