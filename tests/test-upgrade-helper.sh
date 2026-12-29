#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
export sandbox
mkdir -p "$sandbox"/{bin,dev,etc/{init.d,rc.d},lib/upgrade/keep.d,proc/self,sbin,tmp,images}
mkdir -p "$sandbox"/sys/{class/block/{sda/queue,sda2},firmware/efi}

# Redirect all system paths in a private copy. No host disk or network access.
python3 - "$sandbox" <<'PY'
from pathlib import Path
import re
import sys
root = Path(sys.argv[1])
script = Path('files/usr/sbin/upgrade-x86').read_text()
script = re.sub(r'/(?:dev/(?!null)|etc/|lib/|proc/|sys/|sbin/sysupgrade|tmp/)',
                lambda match: str(root) + match.group(), script)
(root / 'upgrade').write_text(script)
PY
export PATH="$sandbox/bin:$PATH"
printf '#!/bin/sh\necho 0\n' >"$sandbox/bin/id"
printf '#!/bin/sh\necho x86_64\n' >"$sandbox/bin/uname"
printf '#!/bin/sh\nexec "$@"\n' >"$sandbox/bin/busybox"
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
(cd "$sandbox/images" && sha256sum ./*.img.gz | sed 's|  \./|  |' >SHA256SUMS)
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
        test "$(cat "$sandbox/etc/public-enhanced-services")" = tailscale
        if test -e "$sandbox/fail-backup"; then exit 17; fi
        tar -czf "$2" -C "$sandbox" etc/public-enhanced-services
        if test -e "$sandbox/large-backup"; then
            dd if=/dev/zero bs=1 count=1 seek=16777216 of="$2" 2>/dev/null
        fi
        ;;
    -f)
        test "$#" = 3 && test -s "$3"
        test ! -e "$sandbox/etc/public-enhanced-services"
        test -z "$(ls -A "$sandbox/lib/upgrade/keep.d")"
        test "$(tar -xOzf "$2" etc/public-enhanced-services)" = tailscale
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
cat "$sandbox/valid" >>"$sandbox/images/SHA256SUMS"
refuse "$efi"
printf '%064d  %s\n' 0 "${efi##*/}" >"$sandbox/images/SHA256SUMS"
refuse "$efi"
cp "$sandbox/valid" "$sandbox/images/SHA256SUMS"
mv "$efi" "$sandbox/valid-image"
printf 'invalid gzip\n' >"$efi"
(cd "$sandbox/images" && sha256sum "$base-efi.img.gz" >SHA256SUMS)
refuse "$efi"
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
rmdir "$sandbox/sys/firmware/efi"
sh "$sandbox/upgrade" "$bios"
verify_clean
echo 'Upgrade helper preflight, archive cleanup and explicit dispatch passed.'
