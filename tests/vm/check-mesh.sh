#!/bin/sh
# Run only inside a disposable firmware guest.
set -eu
test -x /usr/sbin/mesh-tune
test -x /etc/init.d/mesh-tuning
test -x /usr/libexec/mesh-zt-guard
test -x /usr/sbin/router-check
router-check
uci set dhcp.vmcheck=domain
uci set dhcp.vmcheck.name=router.example.invalid
uci set dhcp.vmcheck.ip=192.0.2.5
uci set ddns.vmcheck=service
uci set ddns.vmcheck.enabled=1
uci set ddns.vmcheck.lookup_host=router.example.invalid
uci set sqm.vmcheck=queue
uci set sqm.vmcheck.enabled=1
uci set firewall.@defaults[0].flow_offloading=1
uci set dhcp.@dnsmasq[0].dns_redirect=1
uci set openclash.config.enable=1
uci set openclash.config.enable_redirect_dns=2
router-check >/tmp/vmcheck.log
grep -q 'dnsmasq.*OpenClash' /tmp/vmcheck.log
grep -q DDNS /tmp/vmcheck.log
grep -q SQM /tmp/vmcheck.log
if grep -q example.invalid /tmp/vmcheck.log; then exit 1; fi
uci set ddns.vmcheck.dns_server=192.0.2.53
uci set dhcp.@dnsmasq[0].dns_redirect=0
if router-check | grep -q 'dnsmasq.*OpenClash'; then exit 1; fi
uci revert openclash
if router-check | grep -q DDNS; then exit 1; fi
uci revert dhcp
uci revert ddns
uci revert sqm
uci revert firewall
test ! -s /var/run/public-mesh/active.nft
if nft list set inet fw4 mesh_recent4 >/dev/null 2>&1; then exit 1; fi
before="$(uci export firewall)"
port="$(uci get tailscale.settings.port)"
uplink="$(ifstatus wan | jsonfilter -e '@.l3_device')"
ucode /usr/libexec/mesh-zt-bindings.uc 1 9993 >/dev/null
/usr/libexec/mesh-zt-guard "$uplink" --check
test ! -f /var/run/mesh-zt-guard/attempts
gro_before="$(ethtool -k "$uplink" | grep -E 'rx-(udp-gro-forwarding|gro-list)' || true)"
uci set tailscale.settings.port=42719
uci set mesh_tuning.main.discovery=1
uci set mesh_tuning.main.udp_gro=1
uci set mesh_tuning.main.openclash=1
uci set mesh_tuning.main.isolate=1
mesh-tune apply
mesh-tune apply
fw4 -q check
fw4 -q reload
nft list set inet fw4 mesh_recent4 | grep -q 'size 128'
nft list chain inet fw4 mesh_output | grep -F "oifname \"$uplink\"" | grep -q 'sport 42719'
test "$(nft list chain inet fw4 input_wan | grep -c 'mesh-discovery-reply')" = 1
nft list chain inet fw4 input_wan | grep 'mesh-discovery-reply' | grep -q '@mesh_recent4'
nft list chain inet fw4 mesh_output | grep -q 'mesh-no-nesting'
nft add chain inet fw4 openclash_mangle_output
mesh-tune openclash
mesh-tune openclash
test "$(nft list chain inet fw4 openclash_mangle_output | grep -c 'mesh-tailscale-direct')" = 1
nft list chain inet fw4 openclash_mangle_output | grep 'mesh-tailscale-direct' | grep -q 'sport 42719'
uci revert mesh_tuning
uci revert tailscale
mesh-tune apply
test "$(uci get tailscale.settings.port)" = "$port"
test "$(uci export firewall)" = "$before"
test "$(ethtool -k "$uplink" | grep -E 'rx-(udp-gro-forwarding|gro-list)' || true)" = "$gro_before"
test ! -s /var/run/public-mesh/active.nft
if nft list set inet fw4 mesh_recent4 >/dev/null 2>&1; then exit 1; fi
fw4 -q check
echo "Opt-in mesh rules, dynamic port, firewall reload, repeats and rollback passed"
