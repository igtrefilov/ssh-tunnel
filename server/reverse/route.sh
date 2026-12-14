#!/bin/bash
set -euo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin
owner=$(id -u revtun@GATEWAY_ID@)
client=$(id -u @SSH_USER@)
test "$client" -gt 0
test "$owner" -gt 0

# Only the dedicated SSH account can activate this local forward.
# sshd expires a disconnected peer via the account's ClientAlive settings.
listening() {
    ss -Hlnte4 'src 127.0.0.1 and sport = :@RETURN_PORT@' |
        grep -Eq "[[:space:]]uid:${owner}[[:space:]]"
}
apply_rule() {
    nft "$@" -f - <<RULE
destroy table ip ssh_return_@GATEWAY_ID@
table ip ssh_return_@GATEWAY_ID@ {
    chain output {
        type nat hook output priority -105; policy accept;
        meta skuid $client ip daddr @GATEWAY_HOST@ tcp dport @GATEWAY_PORT@ counter redirect to :@RETURN_PORT@
    }
}
RULE
}

if [[ ${1:-} == --check ]]; then
    apply_rule -c
    exit 0
fi

nft destroy table ip ssh_return_@GATEWAY_ID@
enabled=0
while true; do
    if listening; then
        if (( ! enabled )) || ! nft list chain ip ssh_return_@GATEWAY_ID@ output >/dev/null 2>&1; then
            apply_rule
            enabled=1
            echo "New SSH forwards to @GATEWAY_ID@:@GATEWAY_PORT@ use the reverse link."
        fi
    elif (( enabled )); then
        nft destroy table ip ssh_return_@GATEWAY_ID@
        enabled=0
        echo "Reverse link absent. Direct path restored."
    fi
    sleep 4
done
