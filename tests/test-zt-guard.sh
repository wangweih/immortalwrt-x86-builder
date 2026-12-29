#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture"/{proc/123,sys/class/net/wan0,sys/class/net/lan0,var/run}
ln -s /usr/bin/zerotier-one "$fixture/proc/123/exe"
printf '5000.00 8000.00\n' >"$fixture/proc/uptime"
awk 'BEGIN {for(i=1;i<=21;i++) printf("0 "); print 1000}' >"$fixture/proc/123/stat"
printf '72\n' >"$fixture/sys/class/net/wan0/ifindex"
printf '7\n' >"$fixture/sys/class/net/lan0/ifindex"
sed -e "s|/proc/|$fixture/proc/|g" -e "s|/sys/class/net/|$fixture/sys/class/net/|g" \
    -e "s|/var/run/|$fixture/var/run/|g" files/usr/libexec/mesh-zt-guard >"$fixture/guard"

# Use the real jq, ownership checks, cooldown and session comparison. Simulate
# procd and the WAN in isolation and capture every signal instead of sending it.
uci() {
    case "$3" in
        mesh_tuning.main.zerotier_rebind) echo "$opt_in" ;;
        mesh_tuning.main.uplink) echo wan ;;
        zerotier.global.enabled) echo 1 ;;
        *) return 1 ;;
    esac
}
ubus() {
    case "$2 $3" in
        'network.interface.wan status')
            echo '{"up":true,"uptime":92,"l3_device":"wan0","ipv4-address":[{"address":"192.0.2.1"}]}' ;;
        'service list')
            echo '{"zerotier":{"instances":{"instance1":{"running":true,"pid":123,"command":["/usr/bin/zerotier-one"],"respawn":{"retry":5,"timeout":5,"threshold":3600}}}}}' ;;
        'service signal') printf '%s\n' "$4" >>"$fixture/signals" ;;
        *) return 1 ;;
    esac
}
zerotier-cli() {
    case "$2" in
        info) echo '{"config":{"settings":{"forceTcpRelay":false,"primaryPort":3456}}}' ;;
        listnetworks) echo '[{"status":"OK"}]' ;;
        *) return 1 ;;
    esac
}
ucode() {
    [ "$2" = 123 ] && [ "$3" = 3456 ] || return 1
    cat "$fixture/bindings"
}
pidof() { echo "$daemon"; }
ip() { echo 'default dev wan0 scope link'; }
logger() { :; }
flock() { :; }
sleep() {
    case "$1/$recover" in
        12/1) echo '72 192.0.2.1' >"$fixture/bindings" ;;
        12/2) daemon=124 ;;
        12/3) opt_in=0 ;;
    esac
}
guard() { ( . "$fixture/guard" ); }

opt_in=0 daemon=123 recover=0
echo '71 192.0.2.1' >"$fixture/bindings"
guard wan0
opt_in=1
guard wan0 --check
if guard ../wan0; then echo 'Expected invalid device to fail' >&2; exit 1; fi
daemon=124
guard wan0
daemon=123
for binding in '72 192.0.2.1' '7 192.0.2.1' '0 192.0.2.1' '71 192.0.2.9' ''; do
    echo "$binding" >"$fixture/bindings"
    guard wan0
done
printf '71 192.0.2.1\n72 192.0.2.1\n' >"$fixture/bindings"
guard wan0
for recover in 1 2 3; do
    echo '71 192.0.2.1' >"$fixture/bindings"
    guard wan0
done
test ! -e "$fixture/signals"

recover=0
echo '71 192.0.2.1' >"$fixture/bindings"
guard wan0
guard wan0
jq -se 'length==1 and .[0]=={"name":"zerotier","instance":"instance1","signal":15}' "$fixture/signals" >/dev/null

# A stale socket on an old address only counts with prior evidence for
# the same WAN and daemon. A connection on a live interface stays untouched.
rm -f "$fixture/var/run/mesh-zt-guard/attempts"
echo '71 192.0.2.9' >"$fixture/bindings"
guard wan0
test "$(wc -l <"$fixture/signals")" -eq 1
echo '71 192.0.2.9 123 1000 3456 instance1' >"$fixture/var/run/mesh-zt-guard/healthy-wan"
guard wan0
test "$(wc -l <"$fixture/signals")" -eq 2
printf 'ZeroTier opt-in, ownership, stale device confirmation and cooldown passed.\n'
