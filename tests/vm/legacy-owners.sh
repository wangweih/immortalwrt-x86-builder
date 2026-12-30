#!/bin/sh
# Only after stock-image migration and a second boot, inside the test VM.
set -eu
test "$(cat /sys/class/block/nvme0n1/device/serial | tr -d ' ')" = LAB-X86-NVME
sha256sum -c /srv/qa/private.sha256
test -x /usr/sbin/upgrade-x86
for option in udp_gro isolate zerotier_rebind; do
    uci set "mesh_tuning.main.$option=1"
done
uci set mesh_tuning.main.discovery=1
test "$(router-check | grep -c '旧版脚本')" = 3
for round in 1 2; do
    mesh-tune apply
    fw4 -q check
    fw4 -q reload
    test "$(nft list ruleset | grep -c 'mesh-discovery-reply')" = 1
    for rule in qa-ingress qa-egress qa-v6; do
        test "$(nft list ruleset | grep -c "$rule")" = 1
    done
    if nft list ruleset | grep -q mesh-no-; then exit 1; fi
    test ! -e /var/run/public-mesh/gro
    INTERFACE=wan ACTION=ifup DEVICE=eth1 sh /etc/hotplug.d/iface/95-public-mesh
    /usr/libexec/mesh-zt-guard eth1
    test ! -e /var/run/mesh-zt-guard/attempts
done
uci revert mesh_tuning
mesh-tune apply
sha256sum -c /srv/qa/private.sha256
echo 'Candidate runtime respected all three owners and unrelated discovery rules'
