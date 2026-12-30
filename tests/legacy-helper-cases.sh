#!/usr/bin/env bash
# Sourced by test-upgrade-helper.sh inside a private, diskless sandbox.
mkdir -p "$sandbox/etc"/{hotplug.d/iface,crontabs,zt-wan-guard}
touch "$sandbox/mesh-test"
guard_dir=$sandbox/etc/zt-wan-guard
hooks=$sandbox/etc/hotplug.d/iface
cron=$sandbox/etc/crontabs/root
isolation=$sandbox/etc/init.d/hs-pair
watch=$guard_dir/watch
gro=$hooks/97-hs-udp-gro
event=$hooks/98-zt-wan-guard
archives=$sandbox/inspected.tar.gz
save_uci=$sandbox/no-mesh-uci
cp "$sandbox/uci" "$save_uci"
cp "$sandbox/images/firmware.manifest" "$sandbox/no-mesh-manifest"
printf '%s - 1\n' ethtool ip-full nftables-json zerotier tailscale firewall4 jq ucode >"$sandbox/images/firmware.manifest"
checksums
printf '#!/bin/sh\nnft -f %s\n' "$sandbox/etc/tailscale/no-nesting.nft" >"$isolation"
echo 'table inet hs_pair {}' >"$sandbox/etc/tailscale/no-nesting.nft"
printf '#!/bin/sh\nbase=%s\ncat "$base/site" "$base/bindings.uc"\nsh "$base/port-sync" check\n' "$guard_dir" >"$watch"
printf '#!/bin/sh\nexit 0\n' >"$guard_dir/port-sync"
echo 'not-for-the-log' >"$guard_dir/site"
echo 'exit(0);' >"$guard_dir/bindings.uc"
touch "$guard_dir/unrelated"
chmod +x "$isolation" "$watch" "$guard_dir/port-sync"
printf '# disabled %s run\n17 * * * * true\n' "$watch" >"$cron"
printf '0 1 * * * echo %s\n0 2 * * * %s.disabled run\n' "$watch" "$watch" >>"$cron"
printf '%s.disabled event\n' "$watch" >"$event"
printf 'echo %s event\n' "$watch" >>"$event"
printf '0 * * * * %s check\n' "$watch" >>"$cron"
printf '# ethtool -K wan rx-udp-gro-forwarding on rx-gro-list off\n' >"$gro"
sh "$sandbox/upgrade" "$efi" >"$sandbox/log"
if tar -tzf "$archives" | grep -E 'hs-pair|zt-wan-guard|97-hs-udp-gro'; then exit 1; fi

ln -s ../init.d/hs-pair "$sandbox/etc/rc.d/S78hs-pair"
ln -s ../init.d/hs-pair "$sandbox/etc/rc.d/K11hs-pair"
printf 'ethtool -K wan rx-udp-gro-forwarding on rx-gro-list off\n' >"$gro"
printf '/usr/bin/setsid %s event "$idx"\n' "$watch" >"$event"
printf '*/5 * * * * %s run\n' "$watch" >>"$cron"
cp "$cron" "$sandbox/cron.original"
for pass in 1 2; do
    sh "$sandbox/upgrade" "$efi" >"$sandbox/log"
    tar -tzf "$archives" >"$sandbox/entries"
    while read -r file; do
        if test "$(grep -Fxc "$file" "$sandbox/entries")" != 1; then
            echo "Missing or duplicate legacy member: $file" >&2
            exit 1
        fi
    done <<'ENTRIES'
etc/init.d/hs-pair
etc/rc.d/S78hs-pair
etc/rc.d/K11hs-pair
etc/tailscale/no-nesting.nft
etc/hotplug.d/iface/97-hs-udp-gro
etc/hotplug.d/iface/98-zt-wan-guard
etc/crontabs/root
etc/zt-wan-guard/watch
etc/zt-wan-guard/site
etc/zt-wan-guard/bindings.uc
etc/zt-wan-guard/port-sync
ENTRIES
    if grep -q unrelated "$sandbox/entries" || grep -q not-for-the-log "$sandbox/log"; then exit 1; fi
    tar -xOzf "$archives" etc/crontabs/root | cmp - "$sandbox/cron.original"
    cmp "$cron" "$sandbox/cron.original"
    verify_clean
done
# Never silently drop an active service or turn on two competing mechanisms.
touch "$sandbox/etc/config/mesh_tuning"
printf 'mesh_tuning.main=tuning\nmesh_tuning.main.isolate=0\n' >>"$sandbox/uci"
echo 'mesh_tuning.main.isolate=0' >"$sandbox/pending"
refuse "$efi"
: >"$sandbox/pending"
sh "$sandbox/upgrade" "$efi" >"$sandbox/log"
cp "$save_uci" "$sandbox/uci"
refuse "$efi"
rm "$sandbox/etc/config/mesh_tuning" "$sandbox/pending"
for native in isolate udp_gro zerotier_rebind; do
    echo "mesh_tuning.main.$native=1" >>"$sandbox/uci"
    refuse "$efi"
    grep -Fq "$native" "$sandbox/log"
    cp "$save_uci" "$sandbox/uci"
done
printf '*/5 * * * * %s run\n' "$watch" >>"$cron"
refuse "$efi"
cp "$sandbox/cron.original" "$cron"
ln -s ../init.d/hs-pair "$sandbox/etc/rc.d/S20hs-pair"
refuse "$efi"
rm "$sandbox/etc/rc.d/S20hs-pair" "$sandbox/etc/rc.d/S78hs-pair"
ln -s ../init.d/tailscale "$sandbox/etc/rc.d/S78hs-pair"
refuse "$efi"
rm "$sandbox/etc/rc.d/S78hs-pair"
ln -s ../init.d/hs-pair "$sandbox/etc/rc.d/S78hs-pair"
chmod 777 "$watch"
refuse "$efi"
chmod 755 "$watch"
cp "$guard_dir/site" "$sandbox/site"
rm "$guard_dir/site"
refuse "$efi"
ln -s "$sandbox/site" "$guard_dir/site"
refuse "$efi"
rm "$guard_dir/site"
cp "$sandbox/site" "$guard_dir/site"
touch "$sandbox/drop-sync"
refuse "$efi"
rm "$sandbox/drop-sync"
touch "$sandbox/change-watch"
refuse "$efi"
rm "$sandbox/change-watch"
# An event-only guard must stay event-only. Never synthesize a cron job.
printf '# no jobs\n' >"$cron"
sh "$sandbox/upgrade" "$efi" >"$sandbox/log"
tar -tzf "$archives" >"$sandbox/entries"
grep -Fxq etc/zt-wan-guard/watch "$sandbox/entries"
tar -xOzf "$archives" etc/crontabs/root | cmp - "$cron"
cp "$sandbox/cron.original" "$cron"
# Simulate a later upgrade with only the periodic watchdog enabled.
rm "$event" "$gro" "$sandbox/etc/rc.d/"?*hs-pair
sh "$sandbox/upgrade" "$efi" >"$sandbox/log"
tar -tzf "$archives" >"$sandbox/entries"
grep -Fxq etc/zt-wan-guard/watch "$sandbox/entries"
if grep -Eq '98-zt-wan-guard|97-hs-udp-gro|hs-pair' "$sandbox/entries"; then exit 1; fi
printf '@reboot /bin/sh "%s" run\n' "$watch" >"$cron"
sh "$sandbox/upgrade" "$efi" >"$sandbox/log"
tar -tzf "$archives" | grep -Fxq etc/zt-wan-guard/watch
mv "$sandbox/no-mesh-manifest" "$sandbox/images/firmware.manifest"
checksums
refuse "$efi"
rm "$sandbox/mesh-test" "$cron"
verify_clean
echo 'Legacy ownership, dependency checks, archive integrity and repeat preflights passed.'
