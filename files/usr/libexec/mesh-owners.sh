#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Inspect persistent launch points only. Never run the saved scripts or
# print the contents of rules, cron jobs, or the local watchdog configuration.
mesh_watch_active() {
    [ -f "$1" ] && awk -v watch=/etc/zt-wan-guard/watch -v mode="$2" '
        {
            sub(/#.*/, "")
            gsub(/["\047]/, "")
            i = (mode == "cron" ? ($1 ~ /^@/ ? 2 : 6) : 1)
            if ($i == "exec") i++
            if ($i ~ /^(\/usr\/bin\/)?setsid$/) i++
            if ($i ~ /^(\/bin\/)?(a?sh)$/) i++
            if ($i == watch && $(i+1) ~ /^(event|run)$/) found = 1
        }
        END { exit !found }' "$1"
}

mesh_legacy_owner() {
    local link
    case "$1" in
        isolate)
            [ -x /etc/init.d/hs-pair ] &&
                [ -s /etc/tailscale/no-nesting.nft ] || return 1
            # router-check disables globbing, so restrict expansion to here.
            (
                set +f
                for link in /etc/rc.d/S[0-9][0-9]hs-pair; do
                    if [ -L "$link" ] && [ "$link" -ef /etc/init.d/hs-pair ]; then
                        exit 0
                    fi
                done
                exit 1
            )
            ;;
        udp_gro)
            [ -f /etc/hotplug.d/iface/97-hs-udp-gro ] &&
                grep -q '^[^#]*rx-udp-gro-forwarding' /etc/hotplug.d/iface/97-hs-udp-gro
            ;;
        zerotier_rebind)
            [ -x /etc/zt-wan-guard/watch ] && {
                mesh_watch_active /etc/hotplug.d/iface/98-zt-wan-guard event ||
                    mesh_watch_active /etc/crontabs/root cron
            }
            ;;
        *) return 1 ;;
    esac
}
