#!/bin/sh
# Only for a disposable guest. Exercise two isolated LAN peers without
# forwarding through the guest's router or altering its firewall settings.
set -eu
receiver=''
cleanup() {
    if [ -n "$receiver" ]; then
        kill "$receiver" 2>/dev/null || :
        wait "$receiver" 2>/dev/null || :
    fi
    ip netns delete qaleft 2>/dev/null || :
    ip netns delete qaright 2>/dev/null || :
    ip link delete qabr0 2>/dev/null || :
    rm -f /tmp/qa-bridge-recv
}
trap cleanup EXIT
ip link add qabr0 type bridge
ip link set qabr0 up
for pair in qaleft:1 qaright:2; do
    name=${pair%:*}
    n=${pair#*:}
    ip netns add "$name"
    ip link add "qa$n" type veth peer name "qp$n"
    ip link set "qa$n" master qabr0
    ip link set "qa$n" up
    ip link set "qp$n" netns "$name"
    ip -n "$name" addr add "192.0.2.$n/24" dev "qp$n"
    ip -n "$name" link set "qp$n" up
done
ip netns exec qaright socat -u UDP4-RECVFROM:45678 - >/tmp/qa-bridge-recv &
receiver=$!
for attempt in 1 2 3 4 5; do
    sleep 1
    echo bridge-udp | ip netns exec qaleft socat -u - UDP4-DATAGRAM:192.0.2.2:45678
    if grep -Fxq bridge-udp /tmp/qa-bridge-recv; then
        wait "$receiver"
        receiver=''
        echo "Isolated bridge forwarded UDP between peers"
        exit 0
    fi
done
echo "Bridge failed to forward UDP between peers" >&2
exit 1
