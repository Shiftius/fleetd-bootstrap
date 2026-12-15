#!/bin/bash
# SPDX-License-Identifier: MIT
# Run only on a disposable, root-operated systemd Linux VM with ldb and dpkg-deb.
set -euo pipefail
[[ $EUID == 0 ]] || { printf 'This integration test requires root on a disposable VM.\n' >&2; exit 1; }
features=${1:-false}
[[ $features == true || $features == false ]]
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
dpkg-deb --root-owner-group --build "$pkg" "$work/package.deb" >/dev/null
digest=$(sha256sum "$work/package.deb")
flags=()
if [[ $features == true ]]; then flags+=(--enable-scripts --enable-auto-updates); fi
printf '%s\n' synthetic-enrollment-input | "$helper" install "$id" https://fleet.example.com "$work/package.deb" "${digest%% *}" "${flags[@]}"
test ! -e "$input"
test -f "$state/.enrollment-verified"
[[ $(< "$state/scripts") == "$features" && $(< "$state/auto-updates") == "$features" ]]
[[ $(readlink "$state/bin/orbit/orbit") == "$state/bin/orbit/$platform/stable/orbit" ]]
if [[ $features == true ]]; then test -f "$state/fixture/update-exited"; fi
systemctl is-active --quiet "$unit"
systemctl is-enabled --quiet "$unit"
printf 'PASS: cached key survived restart; scripts and post-cleanup updater policy matched %s.\n' "$features"
