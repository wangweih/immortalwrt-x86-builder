#!/usr/bin/env bash
# Exercise the installed entry points without running a hook or changing host state.
set -eu
cd "$(dirname "$0")/.."
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
export fixture
mkdir -p "$fixture"/{bin,etc/{init.d,rc.d,tailscale,hotplug.d/iface,crontabs,zt-wan-guard},sys/class/net/wan0}
for src in files/usr/sbin/{mesh-tune,router-check} files/usr/libexec/mesh-* files/etc/hotplug.d/iface/95-public-mesh; do
    dest="$fixture/${src#files/}"
    mkdir -p "$(dirname "$dest")"
    sed -e "s|/etc/|$fixture/etc/|g" -e "s|/var/run/|$fixture/var/run/|g" \
        -e "s|/usr/libexec/|$fixture/usr/libexec/|g" -e "s|/usr/sbin/|$fixture/usr/sbin/|g" \
        -e "s|/sys/class/net/|$fixture/sys/class/net/|g" "$src" >"$dest"
    chmod +x "$dest"
done
export PATH="$fixture/bin:$fixture/usr/sbin:$PATH"
cat >"$fixture/bin/uci" <<'SH'
#!/bin/sh
case "$3" in
    mesh_tuning.main.uplink) echo wan ;;
    mesh_tuning.main.discovery|zerotier.global.enabled) echo 1 ;;
    mesh_tuning.main.isolate|mesh_tuning.main.udp_gro|mesh_tuning.main.zerotier_rebind) echo "${opt_in:-1}" ;;
    *) exit 1 ;;
esac
SH
cat >"$fixture/bin/ethtool" <<'SH'
#!/bin/sh
case "$1" in
    -k) printf 'rx-udp-gro-forwarding: off\nrx-gro-list: on\n' ;;
    -K) echo "$*" >>"$fixture/changes" ;;
esac
SH
echo 72 >"$fixture/sys/class/net/wan0/ifindex"
printf '#!/bin/sh\necho default dev wan0\n' >"$fixture/bin/ip"
cat >"$fixture/bin/ifstatus" <<'SH'
#!/bin/sh
echo '{"up":true,"l3_device":"wan0"}'
SH
printf '#!/bin/sh\necho attempt >>"$fixture/guard"\n' >"$fixture/bin/sleep"
for cmd in fw4 flock logger; do printf '#!/bin/sh\nexit 0\n' >"$fixture/bin/$cmd"; done
for cmd in nft ubus; do printf '#!/bin/sh\nexit 1\n' >"$fixture/bin/$cmd"; done
chmod +x "$fixture"/bin/*

hooks="$fixture/etc/hotplug.d/iface"
watch="$fixture/etc/zt-wan-guard/watch"
cron="$fixture/etc/crontabs/root"
guard="$fixture/usr/libexec/mesh-zt-guard"
rules="$fixture/var/run/public-mesh/active.nft"
init="$fixture/etc/init.d/hs-pair"
gro="$hooks/97-hs-udp-gro"
event="$hooks/98-zt-wan-guard"
printf '#!/bin/sh\ntouch "$fixture/unexpected"\n' >"$watch"
printf '#!/bin/sh\nnft -f "%s"\n' "$fixture/etc/tailscale/no-nesting.nft" >"$init"
chmod +x "$watch" "$init"
echo 'table inet hs_pair {}' >"$fixture/etc/tailscale/no-nesting.nft"
ln -s ../init.d/hs-pair "$fixture/etc/rc.d/K11hs-pair"
printf '  # */5 * * * * %s run\n1 * * * * true # %s run\n' "$watch" "$watch" >"$cron"
printf '0 * * * * echo %s\n1 * * * * %s.disabled run\n' "$watch" "$watch" >>"$cron"
echo '# rx-udp-gro-forwarding on rx-gro-list off' >"$gro"
printf '# %s event\n%s.disabled event\n' "$watch" "$watch" >"$event"
printf 'echo %s event\n' "$watch" >>"$event"
printf '0 * * * * %s check\n' "$watch" >>"$cron"
ln -s ../init.d/missing "$fixture/etc/rc.d/S25hs-pair"

# Disabled owners must not suppress the native features.
mesh-tune apply
grep -q mesh-no-nesting "$rules"
grep -q 'rx-udp-gro-forwarding on' "$fixture/changes"
"$guard" wan0
test -s "$fixture/guard"
rm "$fixture/changes" "$fixture/guard"

# An enabled old implementation takes precedence even if the user turns on
# all new switches. Do not roll GRO back under the active legacy handler.
ln -s ../init.d/hs-pair "$fixture/etc/rc.d/S78hs-pair"
echo 'ethtool -K wan0 rx-udp-gro-forwarding on rx-gro-list off' >"$gro"
printf '*/5 * * * * %s run\n' "$watch" >>"$cron"
for repeat in 1 2; do
    mesh-tune apply
    grep -q mesh-discovery-reply "$rules"
    if grep -q 'mesh-no-' "$rules"; then echo 'duplicate tunnel rules'; exit 1; fi
    test ! -f "$fixture/changes"
    "$guard" wan0
    test ! -f "$fixture/guard"
    router-check >"$fixture/messages"
    for flag in '双隧道隔离' 'UDP' 'ZeroTier'; do grep -q "$flag" "$fixture/messages"; done
done
opt_in=0 router-check >"$fixture/info"
grep -q 双隧道隔离 "$fixture/info"
if grep -q 已跳过 "$fixture/info"; then exit 1; fi
for shell in sh ash /bin/sh /bin/ash; do
    printf '*/5 * * * * %s "%s" run\n' "$shell" "$watch" >"$cron"
    "$guard" wan0
    test ! -f "$fixture/guard"
done

# Removing just one owner lets only that feature fall back to native.
rm "$fixture/etc/rc.d/S78hs-pair" "$cron"
printf '/usr/bin/setsid "%s" event\n' "$watch" >"$event"
mesh-tune apply
grep -q 'mesh-no-nesting' "$rules"
test ! -f "$fixture/changes"
"$guard" wan0
test ! -f "$fixture/guard"
rm "$gro"
chmod -x "$watch"
mesh-tune apply
grep -q 'rx-udp-gro-forwarding on' "$fixture/changes"
"$guard" wan0
test -s "$fixture/guard"
test ! -e "$fixture/unexpected"

# Exercise WAN dispatch independently of the guard's own checks. Make the
# fake worker synchronous in this fixture so a late launch cannot hide.
sed 's/ 2>\&1 \&$/ 2>\&1/' "$hooks/95-public-mesh" >"$fixture/hotplug"
printf '#!/bin/sh\necho "$1" >>"$fixture/launched"\n' >"$guard"
chmod +x "$watch"
INTERFACE=wan DEVICE=wan0 ACTION=ifup sh "$fixture/hotplug"
test ! -e "$fixture/launched"
rm "$event"
INTERFACE=wan DEVICE=wan0 ACTION=ifup sh "$fixture/hotplug"
test "$(cat "$fixture/launched")" = wan0
echo 'Runtime legacy preference, native fallback and separate controls passed.'
