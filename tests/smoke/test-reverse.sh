#!/usr/bin/env bash
# Feed the real watcher fake socket states. Never edit host firewall rules.
set -euo pipefail
deploy=$(dirname "$0")/../../server/reverse/deploy.py
key=$1
preview=$("$deploy" jump --dry-run --gateway-id 41 --gateway-host 192.0.2.41 \
    --ssh-user test-user --return-port 18222 --public-key-file "$key")
if "$deploy" jump --dry-run --gateway-host 192.0.2.41 --ssh-user 'invalid;id' \
        --public-key-file "$key" >/dev/null 2>&1; then
    exit 1
fi
if "$deploy" gateway --dry-run --jump-host 192.0.2.40 --return-port 22 \
        --public-key-file "$key" >/dev/null 2>&1; then
    exit 1
fi
step=0
active=0
id() {
    case $2 in
        test-user) echo 1001 ;;
        revtun41) echo 997 ;;
        *) exit 1 ;;
    esac
}
ss() {
    [[ $* == *'src 127.0.0.1 and sport = :18222'* ]] || exit 1
    case $step in
        0) echo 'LISTEN uid:9971 wrong-owner' ;;
        1|2) echo 'LISTEN uid:997 service' ;;
    esac
}
nft() {
    case "$*" in
        'destroy table ip ssh_return_41') active=0 ;;
        'list chain ip ssh_return_41 output') (( active )) ;;
        '-f -')
            rules=$(cat)
            [[ $rules == *'meta skuid 1001 ip daddr 192.0.2.41 tcp dport 2222 counter redirect to :18222'* ]]
            active=1 ;;
        *) exit 1 ;;
    esac
}
sleep() {
    case $step in
        0) [[ $active == 0 ]] ;;
        1|2) [[ $active == 1 ]]; active=0 ;; # model an external firewall reload
        3) [[ $active == 0 ]]; exit 0 ;;
        *) exit 1 ;;
    esac
    step=$((step + 1))
}
readonly -f nft ss id sleep
source <(sed -n '/^#!\/bin\/bash$/,/^done$/p' <<< "$preview")
exit 1
