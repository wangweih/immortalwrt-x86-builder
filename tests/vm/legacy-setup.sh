#!/bin/sh
# Synthetic fixtures for the disposable, network-isolated NVMe guest only.
set -eu
test "$QA_PHASE" = setup
test "$(cat /sys/class/block/nvme0n1/device/serial | tr -d ' ')" = LAB-X86-NVME
test "$QA_STATE" = /srv/qa && test -s "$QA_STATE/sentinel"
umask 077
mkdir -p /etc/tailscale /etc/zt-wan-guard /etc/crontabs /etc/openclash/custom /srv/qa/zt
cat >/etc/tailscale/no-nesting.nft <<'EOF'
table inet hs_pair {
 chain output {
  type filter hook output priority -151; policy accept;
  oifname "zt*" udp sport 42817 counter drop comment "qa-egress"
  oifname "tailscale0" ip6 daddr 2001:db8:4::/64 meta l4proto udp counter drop comment "qa-v6"
 }
 chain input {
  type filter hook input priority -151; policy accept;
  iifname "zt*" udp dport 42817 counter drop comment "qa-ingress"
 }
}
EOF
cat >/etc/init.d/hs-pair <<'EOF'
#!/bin/sh /etc/rc.common
START=78
STOP=11
start() {
    nft list table inet hs_pair >/dev/null 2>&1 && return 0
    nft -f /etc/tailscale/no-nesting.nft
}
stop() { nft delete table inet hs_pair 2>/dev/null || :; }
EOF
cat >/etc/hotplug.d/iface/97-hs-udp-gro <<'EOF'
#!/bin/sh
if [ "$INTERFACE" = wan ] && [ "$ACTION" = ifup ] && [ -n "$DEVICE" ]; then
    ethtool -K "$DEVICE" rx-udp-gro-forwarding on rx-gro-list off
fi
EOF
cat >/etc/hotplug.d/iface/98-zt-wan-guard <<'EOF'
#!/bin/sh
if [ "$INTERFACE" = wan ] && [ "$ACTION" = ifup ]; then
    /etc/zt-wan-guard/watch event
fi
EOF
# Test rebind and auxiliary port synchronization without real peer IDs or
# sending any packets. The two drivers share a lock and a single transition.
cat >/etc/zt-wan-guard/watch <<'EOF'
#!/bin/sh
set -eu
base=/etc/zt-wan-guard
exec 7>/tmp/qa-watch.lock
flock -x 7
test -f /tmp/qa-stale || exit 0
test "$(cat "$base/site")" = synthetic-peer
test "$(ucode "$base/bindings.uc")" = stale
sh "$base/port-sync" apply
echo recovered >>/tmp/qa-recovery
rm /tmp/qa-stale
EOF
cat >/etc/zt-wan-guard/port-sync <<'EOF'
#!/bin/sh
set -eu
test "$1" = apply
id=$(nft -a list chain inet qa_sync input | awk '/qa-secondary/ {print $NF}')
nft replace rule inet qa_sync input handle "$id" udp dport 23457 counter comment '"qa-secondary"'
EOF
echo 'print("stale");' >/etc/zt-wan-guard/bindings.uc
echo synthetic-peer >/etc/zt-wan-guard/site
echo never-copy-this >/etc/zt-wan-guard/unrelated
chmod 755 /etc/init.d/hs-pair /etc/hotplug.d/iface/9[78]-* /etc/zt-wan-guard/watch /etc/zt-wan-guard/port-sync
cat >/etc/crontabs/root <<'EOF'
13 3 * * * true
# previous /etc/zt-wan-guard/watch run
*/5 * * * * /etc/zt-wan-guard/watch run
EOF
/etc/init.d/hs-pair enable
/etc/init.d/hs-pair start
INTERFACE=wan DEVICE=eth1 ACTION=ifup sh /etc/hotplug.d/iface/97-hs-udp-gro
echo 'synthetic-state' >/etc/tailscale/tailscaled.state
echo 'synthetic-identity' >/srv/qa/zt/identity.secret
printf '#!/bin/sh\n# synthetic custom hook\n' >/etc/openclash/custom/openclash_custom_firewall_rules.sh
uci set zerotier.global.config_path=/srv/qa/zt
uci set zerotier.global.copy_config_path=0
uci set zerotier.global.enabled=0
uci set tailscale.settings.port=42817
uci set tailscale.settings.state_file=/etc/tailscale/tailscaled.state
uci set 'smartdns.@smartdns[0].enabled=1'
uci set 'smartdns.@smartdns[0].port=6053'
uci set 'dhcp.@dnsmasq[0].dns_redirect=1'
uci commit
# Keep VPN clients offline. Their private state is represented by sentinels.
for app in ddns smartdns; do /etc/init.d/$app enable; done
sha256sum /etc/init.d/hs-pair /etc/tailscale/no-nesting.nft /etc/hotplug.d/iface/97-hs-udp-gro \
    /etc/hotplug.d/iface/98-zt-wan-guard /etc/zt-wan-guard/watch /etc/zt-wan-guard/port-sync \
    /etc/zt-wan-guard/site /etc/zt-wan-guard/bindings.uc /etc/crontabs/root \
    /etc/openclash/custom/openclash_custom_firewall_rules.sh /etc/tailscale/tailscaled.state \
    /srv/qa/zt/identity.secret >"$QA_STATE/private.sha256"
echo 'Synthetic policies, hooks, schedule, client state and data are ready'
