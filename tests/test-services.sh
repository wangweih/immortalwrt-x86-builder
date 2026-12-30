#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture"/{tmp,www/luci-static,uci}

# Run the real defaults against an isolated filesystem and UCI key store.
uci() {
    if [ "$1" = -q ]; then shift; fi
    case "$1" in
        get) cat "$fixture/uci/$2" 2>/dev/null ;;
        set) printf '%s\n' "${2#*=}" >"$fixture/uci/${2%%=*}" ;;
        commit) : ;;
        *) echo "Unexpected UCI operation: $1" >&2; exit 1 ;;
    esac
}

run_default() {
    sed -e "s|/tmp/public-enhanced-|$fixture/tmp/public-enhanced-|g" \
        -e "s|/www/|$fixture/www/|g" "files/etc/uci-defaults/$1" >"$fixture/default"
    ( . "$fixture/default" )
}

mkdir "$fixture"/www/luci-static/{bootstrap,bootstrap-light,argon,material}
uci set luci.main=core
uci set luci.main.mediaurlbase=/luci-static/bootstrap-light
uci set luci.themes.Argon=/luci-static/custom
uci set adblock.global=adblock
uci set adblock.global.adb_enabled=1
uci set 'dhcp.@dnsmasq[0]=dnsmasq'
uci set 'dhcp.@dnsmasq[0].dns_redirect=1'
uci set 'dhcp.@dnsmasq[0].server=127.0.0.1#6054'
uci set upnpd.config=upnpd
uci set upnpd.config.enabled=1
uci set 'smartdns.@smartdns[0]=smartdns'
uci set 'smartdns.@smartdns[0].port=6054'
run_default 29-public-themes
# A theme package may change the active selection in its 30_* default.
uci set luci.main.mediaurlbase=/luci-static/material
run_default 91-public-services
test "$(uci get luci.main.mediaurlbase)" = /luci-static/bootstrap-light
test "$(uci get luci.themes.Argon)" = /luci-static/custom
test "$(uci get luci.themes.Material)" = /luci-static/material
test ! -e "$fixture/uci/luci.themes.OpenWrt2020"
test "$(uci get 'smartdns.@smartdns[0].port')" = 6054
test "$(uci get adblock.global.adb_enabled)" = 1
test "$(uci get 'dhcp.@dnsmasq[0].dns_redirect')" = 1
test "$(uci get upnpd.config.enabled)" = 1

mkdir "$fixture/www/luci-static/openwrt2020"
run_default 29-public-themes
touch "$fixture/tmp/public-enhanced-fresh-install"
uci set luci.main.mediaurlbase=/luci-static/bootstrap
run_default 91-public-services
test "$(uci get luci.themes.OpenWrt2020)" = /luci-static/openwrt2020
test "$(uci get luci.main.mediaurlbase)" = /luci-static/bootstrap
test "$(uci get adblock.global.adb_enabled)" = 0
test "$(uci get adblock.global.adb_dns)" = dnsmasq
test "$(uci get adblock.global.adb_nftforce)" = 0
test "$(uci get 'dhcp.@dnsmasq[0].dns_redirect')" = 0
test "$(uci get 'dhcp.@dnsmasq[0].server')" = '127.0.0.1#6054'
test "$(uci get upnpd.config.enabled)" = 0
test "$(uci get upnpd.config.secure_mode)" = 1
test "$(uci get 'smartdns.@smartdns[0].enabled')" = 0
test "$(uci get 'smartdns.@smartdns[0].port')" = 6053
test "$(uci get 'smartdns.@smartdns[0].auto_set_dnsmasq')" = 0
test "$(uci get 'smartdns.@smartdns[0].bind_device')" = 1
test "$(uci get 'smartdns.@smartdns[0].bind_device_name')" = lo
printf 'Theme migration and fresh service defaults passed.\n'
