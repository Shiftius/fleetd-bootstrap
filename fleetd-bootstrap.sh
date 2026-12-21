#!/bin/bash
# SPDX-License-Identifier: MIT
set +x
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/bin
umask 077
unset ORBIT_ENROLL_SECRET ORBIT_ENROLL_SECRET_PATH bootstrap_input

usage() {
    printf '%s\n' 'Usage: fleetd-bootstrap.sh install ID HTTPS_ORIGIN CONFIGLESS_PACKAGE SHA256 [--enable-scripts] [--enable-auto-updates]' \
        'Provide the enrollment secret on stdin. One independent Linux systemd service per ID.'
}
fail() { printf 'fleetd-bootstrap: %s\n' "$1" >&2; exit 1; }

request_fleet_refresh() {
    local token status
    [[ -s $data/identifier ]] || fail 'missing Fleet device token for host-detail refresh'
    token=$(< "$data/identifier")
    [[ $token =~ ^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$ ]] ||
        fail 'invalid Fleet device token for host-detail refresh'
    # Device tokens authorize only this host. Keep them out of argv and error output.
    status=$(printf 'url = "%s/api/v1/fleet/device/%s/refetch"\n' "$origin" "$token" |
        curl --disable --config - --request POST --proto '=https' --silent --fail \
            --connect-timeout 3 --max-time 5 --output /dev/null --write-out '%{http_code}' 2>/dev/null) ||
        fail "Fleet did not accept the host-detail refresh request for $instance at $origin"
    [[ $status == 2[0-9][0-9] ]] ||
        fail "Fleet did not accept the host-detail refresh request for $instance at $origin"
}

if [[ ${1:-} == --help ]]; then usage; exit 0; fi
mode=${1:-}
instance=${2:-}
[[ $instance =~ ^[a-z][a-z0-9-]{0,30}$ ]] || fail 'invalid instance ID (see --help)'
case $mode in
    install)
        [[ $# -ge 5 ]] || fail 'invalid arguments (see --help)'
        origin=$3 package=$4 digest=$5 scripts=false auto_updates=false
        shift 5
        for option do
            case $option in
                --enable-scripts) scripts=true ;;
                --enable-auto-updates) auto_updates=true ;;
                *) fail 'invalid install option (see --help)' ;;
            esac
        done
        [[ $origin =~ ^https://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?$ ]] || fail 'expected a bare HTTPS origin'
        [[ $digest =~ ^[a-f0-9]{64}$ ]] || fail 'expected a lowercase SHA-256 digest'
        case $package in *.deb) format=deb ;; *.rpm) format=rpm ;; *) fail 'expected a DEB or RPM' ;; esac
        [[ -f $package ]] || fail 'package is not a regular file'
        ;;
    _run|_expire) [[ $# == 2 ]] || fail 'invalid internal arguments' ;;
    *) fail 'invalid command (see --help)' ;;
esac
[[ $(uname -s) == Linux && $EUID == 0 ]] || fail 'requires Linux and root'

store=/opt/fleetd-bootstrap
runtime=/run/fleetd-bootstrap
data=$store/$instance
input=$runtime/$instance.secret
service=fleetd-bootstrap-$instance.service
unit=/etc/systemd/system/$service
timer=fleetd-bootstrap-expire-$instance
marker=bootstrap-no-enrollment-credential

read_update_policy() {
    stored_auto_updates=false
    if [[ -f $data/auto-updates ]]; then
        IFS= read -r stored_auto_updates < "$data/auto-updates"
    fi
    [[ $stored_auto_updates == true || $stored_auto_updates == false ]] || fail 'invalid stored update policy'
}

if [[ $mode == _run ]]; then
    [[ -f $data/.managed ]] || fail 'missing instance state'
    IFS= read -r origin < "$data/origin"
    IFS= read -r binary < "$data/orbit-binary"
    IFS= read -r scripts < "$data/scripts"
    read_update_policy
    options=("PATH=$PATH" "ORBIT_FLEET_URL=$origin"
             'ORBIT_ORBIT_CHANNEL=stable' 'ORBIT_OSQUERYD_CHANNEL=stable' 'ORBIT_UPDATE_INTERVAL=15m0s'
             'ORBIT_UPDATE_URL=https://updates.fleetdm.com')
    if [[ -s $input ]]; then
        options+=("ORBIT_ENROLL_SECRET_PATH=$input")
        # Keep the verified payload and prevent scripts from accessing enrollment input.
        stored_auto_updates=false
        scripts=false
        # Keep enrollment-time agent output (including remote errors) out of logs.
        exec >/dev/null 2>&1
    else
        # A non-credential value satisfies older Orbit startup validation.
        options+=("ORBIT_ENROLL_SECRET=$marker")
    fi
    options+=("ORBIT_ENABLE_SCRIPTS=$scripts")
    args=(--root-dir "$data")
    if [[ $stored_auto_updates == false ]]; then args+=(--disable-updates); fi
    umask 022
    exec env -i "${options[@]}" /usr/bin/unshare --mount --pid --fork --mount-proc \
        --propagation private --kill-child=SIGTERM -- "$data/$binary" "${args[@]}"
fi

if [[ $mode == _expire ]]; then
    # No lock: expiration must also work if the installer is stuck or gone.
    [[ -f $data/.managed && -e $input ]] || exit 0
    rm -f -- "$input"
    systemctl stop "$service"
    exit
fi

[[ -r /sys/fs/cgroup/cgroup.controllers && -d /run/systemd/system ]] || fail 'requires systemd and cgroup v2'
[[ $(findmnt -n -o FSTYPE --target /run) == tmpfs ]] || fail '/run must be a tmpfs'
for dir in "$store" "$runtime"; do
    [[ ! -L $dir ]] || fail 'installation directory is a symlink'
    install -d -m 0700 -- "$dir"
    [[ $(stat -c %u:%a -- "$dir") == 0:700 ]] || fail 'installation directory is not root-private'
done
exec 9>"$store/.$instance.lock"
flock -n 9 || fail 'another installation of this instance is running'
[[ ! -e $input ]] || fail 'previous enrollment input has not expired'
if [[ -e $data || -L $data || -e $unit || -L $unit ]]; then
    [[ ! -L $data && ! -L $unit && -f $data/.managed && -f $unit ]] || fail 'instance path already in use'
    read_update_policy
    [[ $(< "$data/origin") == "$origin" && $(< "$data/digest") == "$digest" &&
       $(< "$data/scripts") == "$scripts" && $stored_auto_updates == "$auto_updates" ]] ||
        fail 'refusing to change an existing instance'
    [[ -f $data/.enrollment-verified && -s $data/secret-orbit-node-key.txt ]] &&
        systemctl is-enabled --quiet "$service" &&
        systemctl is-active --quiet "$service" || fail 'existing installation requires repair'
    printf 'Already installed: %s\n' "$service"
    exit 0
fi
command -v ldb >/dev/null || fail 'RocksDB ldb is required to verify osquery enrollment'
if [[ $scripts == true ]]; then
    command -v curl >/dev/null || fail 'curl is required to request a Fleet host-detail refresh'
fi
[[ $(systemctl show --property=LoadState --value "$service") == not-found ]] || fail 'systemd unit name already in use'
case $(uname -m) in
    x86_64) platform=linux ;;
    aarch64) platform=linux-arm64 ;;
    *) fail 'unsupported architecture' ;;
esac

stage=$(mktemp -d "$runtime/.stage.XXXXXXXX")
payload=$(mktemp -d "$store/.payload.XXXXXXXX")
started=false
timer_started=false
success=false
cleanup() {
    local result=$?
    trap - EXIT
    rm -f -- "$input"
    if [[ $started == true && $success == false ]]; then
        systemctl disable --now "$service" >/dev/null 2>&1 || systemctl stop "$service" || true
    fi
    if [[ $timer_started == true ]]; then systemctl stop "$timer.timer" >/dev/null 2>&1 || true; fi
    rm -rf -- "$stage" "$payload"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cp -- "$package" "$payload/agent.$format"
computed=$(sha256sum -- "$payload/agent.$format")
[[ ${computed%% *} == "$digest" ]] || fail 'package digest mismatch'
case $format in
    deb) dpkg-deb --extract "$payload/agent.deb" "$payload/tree" ;;
    rpm)
        mkdir "$payload/tree"
        # Keep Orbit's updater directories executable at their packaged modes.
        # Only extraction uses this umask, inside the root-private payload.
        (umask 022 && cd "$payload/tree" && rpm2cpio "$payload/agent.rpm" | cpio -id --quiet --no-absolute-filenames --no-preserve-owner)
        ;;
esac
orbit_tree=$payload/tree/opt/orbit
binary=bin/orbit/$platform/stable/orbit
[[ -d $orbit_tree && ! -L $orbit_tree && -x $orbit_tree/$binary && -x $orbit_tree/bin/osqueryd/$platform/stable/osqueryd ]] || fail 'matching Fleet payload not found'
for path in secret.txt secret-orbit-node-key.txt osquery.db; do
    [[ ! -e $orbit_tree/$path && ! -L $orbit_tree/$path ]] || fail 'package contains enrollment state'
done
for path in origin orbit-binary scripts auto-updates digest .managed .enrollment-verified bootstrap; do
    [[ ! -e $orbit_tree/$path && ! -L $orbit_tree/$path ]] || fail 'package contains a reserved path'
done
chown -R root:root "$orbit_tree"
chmod 0755 "$orbit_tree"
printf '%s\n' "$origin" > "$orbit_tree/origin"
printf '%s\n' "$binary" > "$orbit_tree/orbit-binary"
printf '%s\n' "$scripts" > "$orbit_tree/scripts"
printf '%s\n' "$auto_updates" > "$orbit_tree/auto-updates"
printf '%s\n' "$digest" > "$orbit_tree/digest"
ln -sfnT -- "$data/$binary" "$orbit_tree/bin/orbit/orbit"
touch "$orbit_tree/.managed"
install -m 0700 -- "$0" "$orbit_tree/bootstrap"
mv -- "$orbit_tree" "$data"

# Orbit can exit successfully to let systemd launch the newly updated binary.
restart_policy=on-failure
if [[ $auto_updates == true ]]; then restart_policy=always; fi
cat > "$stage/agent.service" <<EOF
[Unit]
Description=Isolated Fleet agent ($instance)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
ExecStart=$data/bootstrap _run $instance
Restart=$restart_policy
RestartSec=4
KillMode=control-group
TimeoutStopSec=10
LimitCORE=0
UMask=0022

[Install]
WantedBy=multi-user.target
EOF
install -m 0644 -- "$stage/agent.service" "$unit"
systemctl daemon-reload

# Read a single line, without putting the secret in argv or exporting it.
if IFS= read -r -t 30 bootstrap_input; then :; else
    status=$?
    [[ $status == 1 && -n ${bootstrap_input:-} ]] || fail 'missing or timed-out enrollment input'
fi
[[ -n $bootstrap_input && $bootstrap_input != "$marker" && $bootstrap_input != *$'\r'* ]] || fail 'invalid enrollment input'
# Open once, so an expired path cannot be recreated by a delayed installer.
# Write the secret only after the timer is armed.
exec 8> "$input"
systemd-run --quiet --collect --on-active=3m --timer-property=AccuracySec=1s --property=Type=oneshot \
    --unit="$timer" "$data/bootstrap" _expire "$instance" 8>&-
timer_started=true
printf '%s' "$bootstrap_input" >&8
exec 8>&-
unset bootstrap_input
started=true
systemctl start --no-block "$service"

osquery_enrolled() {
    local family
    [[ -s $data/osquery.db/CURRENT ]] || return 1
    # Read osquery's cached TLS node key without locking or changing the live
    # database. Pass only a boolean up: the node key is never printed or saved.
    # The packaged agent can map its logical configurations domain to the
    # default RocksDB family. Recognize both layouts, not arbitrary DB content.
    for family in default configurations; do
        if timeout 4s ldb --db="$data/osquery.db" --secondary_path="$stage/rocksdb" \
            --column_family="$family" --value_hex get nodeKey 2>/dev/null |
            awk '/^0[xX][[:xdigit:]]+$/ { present = 1 } END { exit !present }'; then
            return 0
        fi
    done
    return 1
}
deadline=$((SECONDS + 90))
while [[ ! -s $data/secret-orbit-node-key.txt ]] || ! osquery_enrolled; do
    [[ $SECONDS -lt $deadline && -s $input ]] ||
        fail 'Orbit and osquery enrollment not confirmed; verify the target, package and ldb compatibility'
    sleep 2
done
[[ -s $input && $SECONDS -lt $deadline ]] || fail 'enrollment confirmation expired'
rm -f -- "$input"
# Wait for the old cgroup to stop before checking the credential-free start.
systemctl restart "$service"
processes_ready() {
    local group pid process orbit=false osquery=false
    group=$(systemctl show --property=ControlGroup --value "$service") || return 1
    [[ $group == /* && -r /sys/fs/cgroup$group/cgroup.procs ]] || return 1
    while IFS= read -r pid; do
        { IFS= read -r process < "/proc/$pid/comm"; } 2>/dev/null || continue
        case $process in orbit) orbit=true ;; osqueryd) osquery=true ;; esac
    done < "/sys/fs/cgroup$group/cgroup.procs"
    [[ $orbit == true && $osquery == true ]] && systemctl is-active --quiet "$service"
}
deadline=$((SECONDS + 35))
until processes_ready && osquery_enrolled; do
    [[ $SECONDS -lt $deadline ]] || fail 'Orbit and enrolled osquery did not come up after secret cleanup'
    sleep 2
done
main_pid=$(systemctl show --property=MainPID --value "$service")
sleep 5
[[ $main_pid != 0 && $(systemctl show --property=MainPID --value "$service") == "$main_pid" ]] &&
    processes_ready && osquery_enrolled || fail 'the credential-free service did not stay enrolled and active'
if [[ $scripts == true ]]; then request_fleet_refresh; fi
touch "$data/.enrollment-verified"
systemctl enable --quiet "$service"
success=true
printf 'Installed %s; enrollment input removed.\n' "$service"
