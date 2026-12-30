#!/bin/sh
set -eu
test "$(cat /sys/class/block/nvme0n1/device/serial | tr -d ' ')" = LAB-X86-NVME
test "$QA_STATE" = /srv/qa && test -f "$QA_STATE/private.sha256"
sha256sum -c "$QA_STATE/private.sha256"
test ! -e /etc/public-enhanced-services
test ! -e /lib/upgrade/keep.d/public-enhanced-services
test "$(grep -Ec '^[^#].*/etc/zt-wan-guard/watch run' /etc/crontabs/root)" = 1
test -x /etc/zt-wan-guard/watch
test -x /etc/zt-wan-guard/port-sync
test -L /etc/rc.d/S78hs-pair
test -L /etc/rc.d/K11hs-pair
/etc/init.d/hs-pair enabled
test "$(uci -q get zerotier.global.config_path)" = /srv/qa/zt
test "$(uci -q get tailscale.settings.port)" = 42817
test "$(uci -q get 'smartdns.@smartdns[0].port')" = 6053
test "$(uci -q get 'dhcp.@dnsmasq[0].dns_redirect')" = 1
/etc/init.d/ddns enabled
/etc/init.d/smartdns enabled
if [ "$QA_PHASE" = preflight ]; then
    test -f /etc/zt-wan-guard/unrelated
    test ! -f /etc/config/mesh_tuning
    nft list table inet hs_pair | grep -q qa-ingress
    echo 'Preflight left old firmware and private configuration intact'
    exit 0
fi
test ! -e /etc/zt-wan-guard/unrelated
for flag in isolate udp_gro zerotier_rebind discovery openclash; do
    test "$(uci get "mesh_tuning.main.$flag")" = 0
done
# Prove both owners started via boot, not just because this test invoked them.
for i in $(seq 1 45); do
    if nft list table inet hs_pair >/dev/null 2>&1 && ethtool -k eth1 | grep -q 'rx-udp-gro-forwarding: on'; then break; fi
    sleep 1
done
nft list table inet hs_pair | grep -q qa-ingress
ethtool -k eth1 | grep -q 'rx-udp-gro-forwarding: on'
ethtool -k eth1 | grep -q 'rx-gro-list: off'
for again in 1 2; do
    /etc/init.d/hs-pair start
    mesh-tune apply
    fw4 -q check
    fw4 -q reload
    for rule in qa-ingress qa-v6 qa-egress;do
        test "$(nft list ruleset | grep -c "$rule")" = 1
    done
    if nft list ruleset | grep -q 'mesh-no-'; then exit 1; fi
done
nft add table inet qa_sync
nft add chain inet qa_sync input
nft add rule inet qa_sync input udp dport 23456 counter comment '"qa-secondary"'
touch /tmp/qa-stale
INTERFACE=wan DEVICE=eth1 ACTION=ifup sh /etc/hotplug.d/iface/98-zt-wan-guard
test ! -e /tmp/qa-stale
/etc/zt-wan-guard/watch run
test "$(wc -l </tmp/qa-recovery)" = 1
test "$(nft list chain inet qa_sync input | grep -c qa-secondary)" = 1
nft list chain inet qa_sync input | grep -q 'dport 23457'
nft delete table inet qa_sync
echo 'Exactly one ingress, IPv6 and egress rule, GRO on, one simulated rebind and port update'
if [ "$QA_PHASE" = reboot ]; then
    sh "$QA_HELPER" "$QA_IMAGE"
    sha256sum -c "$QA_STATE/private.sha256"
    echo 'Repeat helper preflight on migrated public firmware passed'
fi
