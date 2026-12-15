#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -f -- "$work/install.sh" "$work/fleetd-bootstrap.sh"; rmdir -- "$work/staging" "$work"' EXIT
mkdir "$work/staging"
cp "$root/install.sh" "$work/install.sh"
export TMPDIR=$work/staging

# Stub the download and helper; this fixture must not fetch or use real credentials.
uname() { printf '%s\n' "$test_arch"; }
curl() {
    [[ $* == *"https://github.com/Shiftius/fleetd-bootstrap/releases/download/fleetd-configless-1.64.0/$test_package"* ]] || return 3
    local output=
    while [[ $# -gt 0 ]]; do
        if [[ $1 == --output ]]; then output=$2; shift; fi
        shift
    done
    [[ -n $output ]] || return 4
    printf '%s' 'synthetic package' > "$output"
    return "${test_curl_exit:-0}"
}
export -f uname curl
cat > "$work/fleetd-bootstrap.sh" <<'FIXTURE'
#!/usr/bin/env bash
set -euo pipefail
asserted_input=
IFS= read -r asserted_input
[[ $asserted_input == synthetic-input && $1 == install && $2 == demo && $3 == https://fleet.example.com ]]
[[ ${4##*/} == "$test_package" && $(<"$4") == 'synthetic package' && $5 == "$test_sha" ]]
[[ ${*:6} == "${test_flags:-}" ]]
FIXTURE

assert_install() {
    export test_arch=$1 test_package=$3 test_sha=$4
    printf '%s\n' synthetic-input | bash "$work/install.sh" demo https://fleet.example.com "$2"
    [[ $(find "$TMPDIR" -mindepth 1 -print -quit) == '' ]]
}

assert_install x86_64 deb fleet-osquery_1.64.0_amd64.deb f79433793bbf3fd1284d1739933d0d3012e768256fb79fa4c4a8ecd7f7cbaf0e
assert_install aarch64 deb fleet-osquery_1.64.0_arm64.deb 0b9a2a37ce18b7f69d847053b2582248a56fbfc518e1824cfd27257d07de9fd4
assert_install x86_64 rpm fleet-osquery-1.64.0.x86_64.rpm 72c869cb724c98b228ac5712e6077efdca3760d9f13af466449e20fbf03d90be
assert_install aarch64 rpm fleet-osquery-1.64.0.aarch64.rpm fbe37b6db0d8d62b41cbb6c98ff3aa7ddd0e4a4ffc63c6aa42d71b579a66f194

export test_flags='--enable-scripts --enable-auto-updates'
printf '%s\n' synthetic-input | bash "$work/install.sh" demo https://fleet.example.com rpm --enable-scripts --enable-auto-updates
[[ $(find "$TMPDIR" -mindepth 1 -print -quit) == '' ]]
unset test_flags

export test_curl_exit=22
(printf '%s\n' synthetic-input | bash "$work/install.sh" demo https://fleet.example.com rpm) && exit 1
[[ $(find "$TMPDIR" -mindepth 1 -print -quit) == '' ]]
export test_arch=unsupported
bash "$work/install.sh" demo https://fleet.example.com deb < /dev/null && exit 1
printf 'PASS: release URLs and digests, runtime flags, stdin delivery, unsupported architecture, and cleanup\n'
