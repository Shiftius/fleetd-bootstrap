#!/bin/bash
# SPDX-License-Identifier: MIT
# Run only on a disposable, root-operated systemd Linux VM with the package tools.
set -euo pipefail
[[ $EUID == 0 ]] || { printf 'This integration test requires root on a disposable VM.\n' >&2; exit 1; }
features=${1:-false}
format=${2:-deb}
[[ $features == true || $features == false ]]
[[ $format == deb || $format == rpm ]]
helper=$(realpath "$(dirname "$0")/../fleetd-bootstrap.sh")
work=$(mktemp -d)
id=fleet-test-$$
unit=fleetd-bootstrap-$id.service
state=/opt/fleetd-bootstrap/$id
input=/run/fleetd-bootstrap/$id.secret
case $(uname -m) in
    aarch64) arch=arm64; platform=linux-arm64 ;;
    x86_64) arch=amd64; platform=linux ;;
    *) exit 1 ;;
esac
[[ ! -e $state && ! -e /etc/systemd/system/$unit ]] || exit 1
trap 'systemctl disable --now "$unit" >/dev/null 2>&1 || true; rm -rf -- "$work" "$state"; rm -f -- "/etc/systemd/system/$unit" "$input"; systemctl daemon-reload' EXIT

pkg=$work/pkg
orbit=$pkg/opt/orbit
mkdir -p "$pkg/DEBIAN" "$orbit/bin/orbit/$platform/stable" \
    "$orbit/bin/osqueryd/$platform/stable" "$orbit/fixture"
printf 'Package: fleetd-fixture\nVersion: 1\nArchitecture: %s\nMaintainer: Fixture <fixture@example.com>\nDescription: Synthetic test payload\n' "$arch" > "$pkg/DEBIAN/control"
cp /bin/sleep "$orbit/fixture/orbit"
cp /bin/sleep "$orbit/fixture/osqueryd"
cp /bin/sleep "$orbit/bin/osqueryd/$platform/stable/osqueryd"
printf '%s\n' "$features" > "$orbit/fixture/expect-features"
cat > "$orbit/bin/orbit/$platform/stable/orbit" <<'EOF'
#!/bin/bash
set -euo pipefail
root=$2
expected=$(< "$root/fixture/expect-features")
[[ $ORBIT_ORBIT_CHANNEL == stable && $ORBIT_OSQUERYD_CHANNEL == stable ]]
[[ $ORBIT_UPDATE_INTERVAL == 15m0s && $ORBIT_UPDATE_URL == https://updates.fleetdm.com ]]
if [[ -v ORBIT_ENROLL_SECRET_PATH ]]; then
    [[ $ORBIT_ENABLE_SCRIPTS == false && ${3:-} == --disable-updates ]]
    printf 'orbit-test-identity' > "$root/secret-orbit-node-key.txt"
    ldb --db="$root/osquery.db" --create_if_missing put fixture initial
    # An initialized DB, and even an empty nodeKey record, are not enrollment.
    ldb --db="$root/osquery.db" put nodeKey ''
    sleep 7
    test -s "$ORBIT_ENROLL_SECRET_PATH"
    ldb --db="$root/osquery.db" put nodeKey osquery-test-identity
else
    [[ ${ORBIT_ENROLL_SECRET:-} == bootstrap-no-enrollment-credential ]]
    [[ $ORBIT_ENABLE_SCRIPTS == "$expected" ]]
    if [[ $expected == true ]]; then
        printf '%s' 11111111-2222-4333-8444-555555555555 > "$root/identifier"
        # Orbit's updater rejects an existing bin directory with mode 0700.
        [[ $(stat -c %a "$root/bin") == 755 ]]
        [[ $# == 2 ]]
        if [[ ! -e $root/fixture/update-exited ]]; then
            # Simulate Orbit exiting successfully after a signed update.
            touch "$root/fixture/update-exited"
            exit 0
        fi
    else
        [[ ${3:-} == --disable-updates ]]
    fi
fi
"$root/fixture/orbit" 120 &
"$root/fixture/osqueryd" 120 &
wait
EOF
chmod +x "$orbit/bin/orbit/$platform/stable/orbit"
case $format in
    deb)
        package=$work/package.deb
        dpkg-deb --root-owner-group --build "$pkg" "$package" >/dev/null
        ;;
    rpm)
        export FLEET_TEST_RPM_PAYLOAD="$pkg/opt"
        cat > "$work/fleetd-fixture.spec" <<'EOF'
%global _build_id_links none
%global __os_install_post %{nil}
Name: fleetd-fixture
Version: 1
Release: 1
Summary: Synthetic Fleet test payload
License: MIT
AutoReqProv: no

%description
Synthetic Fleet test payload.

%install
mkdir -p "%{buildroot}/opt"
cp -a "$FLEET_TEST_RPM_PAYLOAD/orbit" "%{buildroot}/opt/"

%files
/opt/orbit
EOF
        rpmbuild --quiet --define "_topdir $work/rpm" -bb "$work/fleetd-fixture.spec"
        package=$(find "$work/rpm/RPMS" -type f -name '*.rpm' -print -quit)
        [[ -n $package ]]
        ;;
esac
digest=$(sha256sum "$package")
flags=()
if [[ $features == true ]]; then flags+=(--enable-scripts --enable-auto-updates); fi

# Exercise the post-cleanup refresh request without contacting Fleet.
curl() {
    local config method='' argument
    config=$(cat)
    [[ $config == 'url = "https://fleet.example.com/api/v1/fleet/device/11111111-2222-4333-8444-555555555555'* ]] || return 90
    [[ ! -e $FLEET_TEST_INPUT && ! -e $FLEET_TEST_STATE/.enrollment-verified ]] || return 91
    while [[ $# -gt 0 ]]; do
        argument=$1
        shift
        if [[ $argument == --request ]]; then method=$1; shift; fi
    done
    [[ $method == POST && $config == *'/refetch"' ]] || return 92
    [[ ! -e $FLEET_TEST_STATE/fixture/refreshed ]] || return 93
    touch "$FLEET_TEST_STATE/fixture/refreshed"
    # Acceptance is sufficient; the installer must not fetch updated details.
    printf '200'
}
export FLEET_TEST_STATE=$state FLEET_TEST_INPUT=$input
export -f curl
printf '%s\n' synthetic-enrollment-input | "$helper" install "$id" https://fleet.example.com "$package" "${digest%% *}" "${flags[@]}"
test ! -e "$input"
test -f "$state/.enrollment-verified"
[[ $(< "$state/scripts") == "$features" && $(< "$state/auto-updates") == "$features" ]]
[[ $(readlink "$state/bin/orbit/orbit") == "$state/bin/orbit/$platform/stable/orbit" ]]
if [[ $features == true ]]; then
    test -f "$state/fixture/update-exited"
    test -f "$state/fixture/refreshed"
else
    test ! -f "$state/fixture/refreshed"
fi
systemctl is-active --quiet "$unit"
systemctl is-enabled --quiet "$unit"
printf 'PASS (%s): cached key survived restart; scripts and post-cleanup updater policy matched %s.\n' "$format" "$features"
