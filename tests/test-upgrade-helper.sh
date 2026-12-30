#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
sandbox=$(realpath "$(mktemp -d)")
trap 'rm -rf "$sandbox"' EXIT
export sandbox
mkdir -p "$sandbox"/{bin,dev,etc/{init.d,rc.d,config},lib/upgrade/keep.d,proc/self,sbin,tmp,images}
mkdir -p "$sandbox"/sys/{class/block/{sda/queue,sda2},firmware/efi}

# Redirect all system paths in a private copy. No host disk or network access.
python3 - "$sandbox" <<'PY'
from pathlib import Path
import re
import sys
root = Path(sys.argv[1])
script = Path('files/usr/sbin/upgrade-x86').read_text()
script = script.replace('uid="$(id -u)"', f'uid="{root.stat().st_uid}"')
script = re.sub(r'/(?:dev/(?!null)|etc/|lib/|proc/|sys/|sbin/sysupgrade|tmp/)',
                lambda match: str(root) + match.group(), script)
(root / 'upgrade').write_text(script)
PY
export PATH="$sandbox/bin:$PATH"
printf '#!/bin/sh\necho 0\n' >"$sandbox/bin/id"
printf '#!/bin/sh\necho x86_64\n' >"$sandbox/bin/uname"
printf '#!/bin/sh\nexec "$@"\n' >"$sandbox/bin/busybox"
cat >"$sandbox/bin/ubus" <<'SH'
#!/bin/sh
test "$1 $2 $3" = 'call service list' || exit 2
case "$4" in
    "{\"name\":\"${running:-none}\"}") echo '{"service":{"instances":{"main":{"running":true}}}}' ;;
    *) echo '{}' ;;
esac
SH
cat >"$sandbox/bin/jsonfilter" <<'SH'
#!/bin/sh
test "$2" = '@.*.instances.*.running' && grep -q '"running":true' && echo true
SH
cat >"$sandbox/bin/pidof" <<'SH'
#!/bin/sh
for name do
    if test "$name" = "${process:-}" || test "$name" = "$(cat "$sandbox/late" 2>/dev/null)"; then
        echo 1234
        exit 0
    fi
done
exit 1
SH
cat >"$sandbox/bin/uci" <<'SH'
#!/bin/sh
if test "$1 $2 $3" = '-q changes mesh_tuning'; then
    cat "$sandbox/pending"
    exit $?
fi
test "$1 $2" = '-q get' || exit 2
awk -v key="$3" 'index($0,key "=") == 1 {print substr($0,length(key)+2); found=1} END {exit !found}' "$sandbox/uci"
SH
printf '#!/bin/sh\ncat "$sandbox/listeners"\n' >"$sandbox/bin/netstat"
touch "$sandbox/listeners"
echo 'dhcp.@dnsmasq[0]=dnsmasq' >"$sandbox/uci"
touch "$sandbox/lib/functions.sh"
mkdir "$sandbox/lib/functions"
touch "$sandbox/lib/functions/system.sh"
cat >"$sandbox/lib/upgrade/common.sh" <<'SH'
export_bootdevice() { :; }
export_partdevice() {
    case "$2" in
        0) export "$1=sda" ;;
        2) export "$1=sda2" ;;
        *) return 1 ;;
    esac
}
part_magic_efi() {
    if [ "$1" = "$sandbox/dev/sda" ]; then
        [ -d "$sandbox/sys/firmware/efi" ]
    else
        gzip -dc "$1" | grep -q '^efi'
    fi
}
SH
cat >"$sandbox/etc/openwrt_release" <<'RELEASE'
DISTRIB_ID='ImmortalWrt'
DISTRIB_RELEASE='25.12.2'
DISTRIB_TARGET='x86/64'
RELEASE
printf '8:2\n' >"$sandbox/sys/class/block/sda2/dev"
printf '8388608\n' >"$sandbox/sys/class/block/sda2/size"
printf '512\n' >"$sandbox/sys/class/block/sda/queue/logical_block_size"
printf '1 2 8:2 / / rw - ext4 /dev/root rw\n' >"$sandbox/proc/self/mountinfo"
printf 'public_x86_layout_matches() { :; }\n' >"$sandbox/lib/upgrade/platform.sh"
printf '25.12.2-001122334455\n' >"$sandbox/etc/public-enhanced-release"
touch "$sandbox/etc/public-enhanced-initialized" "$sandbox/dev/sda"
touch "$sandbox/etc/init.d/tailscale"
chmod +x "$sandbox/etc/init.d/tailscale"
ln -s ../init.d/tailscale "$sandbox/etc/rc.d/S80tailscale"
ln -s ../init.d/tailscale "$sandbox/etc/rc.d/S81bad name"

version=25.12.2-012345abcdef
base="immortalwrt-$version-x86-64-generic-ext4-combined"
efi="$sandbox/images/$base-efi.img.gz"
bios="$sandbox/images/$base.img.gz"
printf '%s\n' "$version" >"$sandbox/images/build-version"
printf 'efi\n' | gzip >"$efi"
printf 'bios\n' | gzip >"$bios"
checksums() {
    (cd "$sandbox/images" && sha256sum ./*.img.gz ./firmware.manifest | sed 's|  \./|  |' >SHA256SUMS)
}
echo 'dnsmasq-full - 2.91' >"$sandbox/images/firmware.manifest"
checksums
export version
cat >"$sandbox/bin/curl" <<'SH'
#!/bin/sh
set -eu
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o|--output) out=$2; shift ;;
        https://*) url=$1 ;;
    esac
    shift
done
base=https://github.com/wangweih/immortalwrt-x86-builder/releases
case "$url" in
    "$base/latest/download/build-version"|"$base/download/enhanced-$version/"*) ;;
    *) exit 43 ;;
esac
echo "${url##*/}" >>"$sandbox/downloads"
cp "$sandbox/images/${url##*/}" "$out"
SH
cat >"$sandbox/sbin/sysupgrade" <<'SH'
#!/bin/sh
set -eu
echo "$1" >>"$sandbox/calls"
case "$1" in
    -T) test -s "$2" && test ! -e "$sandbox/fail-preflight" ;;
    -b)
        grep -Fxq "$sandbox/etc/public-enhanced-services" "$sandbox"/lib/upgrade/keep.d/*
        grep -Fxq tailscale "$sandbox/etc/public-enhanced-services"
        if test -e "$sandbox/fail-backup"; then exit 17; fi
        if test -e "$sandbox/start-late"; then echo dockerd >"$sandbox/late"; fi
        if test -f "$sandbox/mesh-test"; then
            # Honor the helper's keep list. OpenWrt also includes root's
            # crontab and the default Tailscale directory independently.
            {
                cat "$sandbox"/lib/upgrade/keep.d/*
                echo "$sandbox/etc/crontabs/root"
            } | sed "s|^$sandbox/||" | sort -u >"$sandbox/paths"
            if test -f "$sandbox/drop-sync"; then
                grep -v '/port-sync$' "$sandbox/paths" >"$sandbox/partial"
                mv "$sandbox/partial" "$sandbox/paths"
            fi
            tar -czf "$2" -C "$sandbox" -T "$sandbox/paths"
            cp "$2" "$sandbox/inspected.tar.gz"
            if test -f "$sandbox/change-watch"; then echo '# modified' >>"$sandbox/etc/zt-wan-guard/watch"; fi
        else
            tar -czf "$2" -C "$sandbox" etc/public-enhanced-services
        fi
        if test -e "$sandbox/large-backup"; then
            dd if=/dev/zero bs=1 count=1 seek=16777216 of="$2" 2>/dev/null
        fi
        ;;
    -f)
        test "$#" = 3 && test -s "$3"
        test ! -e "$sandbox/etc/public-enhanced-services"
        test -z "$(ls -A "$sandbox/lib/upgrade/keep.d")"
        tar -xOzf "$2" etc/public-enhanced-services | grep -Fxq tailscale
        ;;
    *) exit 42 ;;
esac
SH
chmod +x "$sandbox"/bin/* "$sandbox/sbin/sysupgrade"

verify_clean() {
    test ! -e "$sandbox/etc/public-enhanced-services"
    test -z "$(ls -A "$sandbox/lib/upgrade/keep.d")"
}
refuse() {
    : >"$sandbox/calls"
    if sh "$sandbox/upgrade" --apply "$@" >"$sandbox/log" 2>&1; then
        echo 'Unsafe upgrade unexpectedly accepted.' >&2
        exit 1
    fi
    if grep -Fxq -- -f "$sandbox/calls"; then exit 1; fi
}
sh "$sandbox/upgrade"
test "$(cat "$sandbox/calls")" = "$(printf '%s\n' -T -b)"
verify_clean

blocked() {
    local reason=$1
    shift
    : >"$sandbox/downloads"
    refuse "$@"
    grep -Fq "$reason" "$sandbox/log"
    grep -Eiq 'back up.*migrate' "$sandbox/log"
    test ! -s "$sandbox/calls"
    if grep -Fq '.img.gz' "$sandbox/downloads"; then exit 1; fi
    verify_clean
}
removed='dockerd mwan3 unbound https-dns-proxy adguardhome filebrowser nlbwmon'
for app in $removed; do
    # The real mwan3 init script can report running on a clean, disabled system.
    printf '#!/bin/sh\ntest "$1" = running\n' >"$sandbox/etc/init.d/$app"
    chmod +x "$sandbox/etc/init.d/$app"
    running=$app blocked "$app" "$efi"
    ln -s "../init.d/$app" "$sandbox/etc/rc.d/S99$app"
    blocked "$app"
    rm "$sandbox/etc/rc.d/S99$app"
done
process=AdGuardHome blocked adguardhome
process=mwan3track blocked mwan3
process=unbound blocked unbound
process=nlbwmon blocked nlbwmon
sh "$sandbox/upgrade" "$efi"

# Preserve custom DNS, including non-local endpoints, split DNS, and alternative
# listeners. Check every dnsmasq section, without printing its server list.
cp "$sandbox/uci" "$sandbox/default-uci"
dns_fixture() {
    cp "$sandbox/default-uci" "$sandbox/uci"
    echo 'dhcp.@dnsmasq[1]=dnsmasq' >>"$sandbox/uci"
    printf 'dhcp.@dnsmasq[1].%s\n' "$1" >>"$sandbox/uci"
}
for option in 'port=0' 'doh_server=127.0.0.1#7777' 'server=127.0.0.1#5053' \
        'server=::1#5054' 'server=8.8.8.8 /hidden.invalid/127.0.0.1#5054'; do
    dns_fixture "$option"
    cp "$sandbox/uci" "$sandbox/unchanged"
    blocked dnsmasq
    cmp "$sandbox/unchanged" "$sandbox/uci"
    if grep -Fq 'hidden.invalid' "$sandbox/log"; then exit 1; fi
done
dns_fixture 'server=127.0.0.1#6053 127.0.0.1#7874 192.0.2.1#5053 127.0.0.1#50530'
sh "$sandbox/upgrade" "$efi"
dns_fixture 'server=127.0.0.1#5053'
rm "$sandbox/etc/init.d/https-dns-proxy"
sh "$sandbox/upgrade" "$efi"
touch "$sandbox/etc/init.d/https-dns-proxy"
chmod +x "$sandbox/etc/init.d/https-dns-proxy"
echo 'udp 0 0 127.0.0.1:5053 0.0.0.0:* 123/smartdns' >"$sandbox/listeners"
sh "$sandbox/upgrade" "$efi"
dns_fixture 'port=0'
echo 'udp 0 0 0.0.0.0:53 0.0.0.0:* 123/clash_meta' >"$sandbox/listeners"
sh "$sandbox/upgrade" "$efi"
: >"$sandbox/listeners"

# Only a verified target package may exempt its service or DNS dependency.
cp "$sandbox/images/firmware.manifest" "$sandbox/lean"
for package in dockerd mwan3 unbound-daemon https-dns-proxy adguardhome filebrowser nlbwmon; do
    echo "$package - 1.0" >>"$sandbox/images/firmware.manifest"
done
refuse "$efi"
grep -Fq 'manifest' "$sandbox/log"
checksums
running=dockerd sh "$sandbox/upgrade"
running=unbound sh "$sandbox/upgrade" "$efi"
rm "$sandbox/images/firmware.manifest"
running=dockerd blocked dockerd "$efi"
mv "$sandbox/lean" "$sandbox/images/firmware.manifest"
checksums
cp "$sandbox/default-uci" "$sandbox/uci"

touch "$sandbox/start-late"
refuse "$efi"
grep -Fq 'dockerd' "$sandbox/log"
test "$(cat "$sandbox/calls")" = "$(printf '%s\n' -T -b)"
rm "$sandbox/start-late" "$sandbox/late"
verify_clean
mkdir -p "$sandbox/etc/tailscale"
echo fixture >"$sandbox/etc/tailscale/tailscaled.state"
refuse "$efi"
grep -Fq 'Tailscale state' "$sandbox/log"
rm "$sandbox/etc/tailscale/tailscaled.state"
verify_clean
refuse "$bios"
refuse "relative.img.gz"
refuse "$efi" "$efi"
cp "$sandbox/images/SHA256SUMS" "$sandbox/valid"
grep -F "${efi##*/}" "$sandbox/valid" >>"$sandbox/images/SHA256SUMS"
refuse "$efi"
grep -Fq 'ambiguous checksum' "$sandbox/log"
grep -F 'firmware.manifest' "$sandbox/valid" >"$sandbox/images/SHA256SUMS"
printf '%064d  %s\n' 0 "${efi##*/}" >>"$sandbox/images/SHA256SUMS"
refuse "$efi"
grep -Fq 'SHA-256 mismatch' "$sandbox/log"
cp "$sandbox/valid" "$sandbox/images/SHA256SUMS"
mv "$efi" "$sandbox/valid-image"
printf 'invalid gzip\n' >"$efi"
checksums
refuse "$efi"
grep -Fq 'Corrupt firmware archive' "$sandbox/log"
mv "$sandbox/valid-image" "$efi"
cp "$sandbox/valid" "$sandbox/images/SHA256SUMS"
printf 'keep\n' >"$sandbox/etc/public-enhanced-services"
refuse "$efi"
test "$(cat "$sandbox/etc/public-enhanced-services")" = keep
rm "$sandbox/etc/public-enhanced-services"
keep="$sandbox/lib/upgrade/keep.d/public-enhanced-services"
printf 'original\n' >"$keep"
refuse "$efi"
test "$(cat "$keep")" = original
test ! -e "$sandbox/etc/public-enhanced-services"
rm "$keep"
printf '8:3\n' >"$sandbox/sys/class/block/sda2/dev"
refuse "$efi"
printf '8:2\n' >"$sandbox/sys/class/block/sda2/dev"
for flag in fail-preflight fail-backup large-backup; do
    touch "$sandbox/$flag"
    refuse "$efi"
    verify_clean
    rm "$sandbox/$flag"
done
printf '4194304\n' >"$sandbox/sys/class/block/sda2/size"
refuse "$efi"
printf '8388608\n' >"$sandbox/sys/class/block/sda2/size"
rm "$sandbox/etc/public-enhanced-release" "$sandbox/etc/public-enhanced-initialized"
refuse "$efi"
touch "$sandbox/etc/n100-profile-initialized"
printf 'platform_n100_layout_matches() { :; }\n' >"$sandbox/lib/upgrade/platform.sh"
: >"$sandbox/calls"
sh "$sandbox/upgrade" --apply "$efi"
test "$(cat "$sandbox/calls")" = "$(printf '%s\n' -T -b -f)"
verify_clean
rm "$sandbox/etc/n100-profile-initialized"
printf 'public_x86_layout_matches() { :; }\n' >"$sandbox/lib/upgrade/platform.sh"
printf '25.12.2-001122334455\n' >"$sandbox/etc/public-enhanced-release"
touch "$sandbox/etc/public-enhanced-initialized"
. tests/legacy-helper-cases.sh
rmdir "$sandbox/sys/firmware/efi"
sh "$sandbox/upgrade" "$bios"
verify_clean
echo 'Upgrade helper preflight, archive cleanup and explicit dispatch passed.'
