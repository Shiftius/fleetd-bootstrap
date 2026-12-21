#!/bin/bash
# SPDX-License-Identifier: MIT
set -euo pipefail
helper=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/fleetd-bootstrap.sh
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

# Load the request function without invoking the root-only installer.
# shellcheck source=/dev/null
source <(sed -n '/^fail() {/,/^if \[\[ \${1:-} == --help/p' "$helper" | sed '$d')

token=11111111-2222-4333-8444-555555555555
origin=https://fleet.example.com
instance=fixture

curl() {
    printf 'request\n' >> "$data/requests"
    local config
    config=$(cat)
    [[ $config == "url = \"$origin/api/v1/fleet/device/$token/refetch\"" ]] || return 90
    [[ $* != *"$token"* && $* == *'--request POST'* && $* == *'--output /dev/null'* ]] || return 91
    printf '%s' "$response_status"
    printf 'synthetic-response-error %s\n' "$token" >&2
    return "${request_exit:-0}"
}

sleep() { touch "$data/polled"; return 99; }

run_case() {
    local scenario=$1
    data=$work/$scenario
    mkdir "$data"
    printf '%s' "$token" > "$data/identifier"
    request_exit=0
    response_status=200
    case $scenario in
        rejected) request_exit=22 ;;
        transport-failure) request_exit=7 ;;
        redirect) response_status=302 ;;
        missing-token) rm "$data/identifier" ;;
        invalid-token) printf '\nurl = "https://unexpected.example.com"\n' >> "$data/identifier" ;;
    esac
    if [[ $scenario == accepted ]]; then
        (request_fleet_refresh) > "$data/output" 2>&1
        test ! -s "$data/output"
    else
        (request_fleet_refresh) > "$data/output" 2>&1 && return 1
        grep -q 'fleetd-bootstrap:' "$data/output"
    fi
    case $scenario in
        missing-token|invalid-token) test ! -e "$data/requests" ;;
        *)
            [[ $(< "$data/requests") == request ]]
            if [[ $scenario != accepted ]]; then
                grep -Fq "for $instance at $origin" "$data/output"
            fi
            ;;
    esac
    test ! -e "$data/polled"
    if grep -Eq "$token|synthetic-response-error|scripts_enabled" "$data/output"; then
        printf 'Request data leaked in %s\n' "$scenario" >&2
        return 1
    fi
    printf 'PASS: %s\n' "$scenario"
}

run_case accepted
run_case rejected
run_case transport-failure
run_case redirect
run_case missing-token
run_case invalid-token
