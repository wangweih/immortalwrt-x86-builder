#!/usr/bin/env bash
set -euo pipefail
if [[ $# != 2 ]]; then
    echo "Usage: $0 SDK_DIR OUT_DIR" >&2
    exit 2
fi

export LC_ALL=C SOURCE_DATE_EPOCH=1792454400
project=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
recipe="$project/packages/openclash"
sdk=$(cd -- "$1" && pwd)
mkdir -p -- "$2"
out=$(cd -- "$2" && pwd)
apk="$sdk/staging_dir/host/bin/apk"
test -x "$apk"
test "$(uname -s):$(uname -m)" = Linux:x86_64

umask 077
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
while IFS=$'\t' read -r name ref hash url license; do
    curl -fSsL --proto '=https' --retry 3 --max-time 240 "$url" -o "$work/$name"
    printf '%s  %s\n' "$hash" "$work/$name" | sha256sum --check --status
done < "$recipe/sources.tsv"
mkdir "$work/luci" "$work/keys"
tar -xzf "$work/immortalwrt-luci" -C "$work/luci" --strip-components=1
source_dir="$work/luci/applications/luci-app-openclash"
leaf="$work/luci/modules/luci-base/src"
make -C "$leaf" -s po2lmo
openssl ecparam -name prime256v1 -genkey -noout -out "$work/openclash-private.pem"
openssl pkey -in "$work/openclash-private.pem" -pubout -out "$work/keys/openclash-build-key.pem"

umask 022
root="$work/payload"
mkdir -p "$root"
OPENCLASH_TEST_SOURCE="$source_dir" PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s "$recipe" -v
python3 "$recipe/prepare_payload.py" "$source_dir" "$root"
package=luci-app-openclash
version=0.48.002-r1001

install -D -m 0644 "$work/openclash-license" "$root/usr/share/licenses/$package/LICENSE"
install -d "$root/usr/lib/lua/luci/i18n"
"$leaf/po2lmo" "$source_dir/po/zh-cn/openclash.zh-cn.po" "$root/usr/lib/lua/luci/i18n/openclash.zh-cn.lmo"
bash -n "$root/etc/init.d/openclash"
bash -n "$root/etc/uci-defaults/luci-openclash"
metadata="$root/lib/apk/packages"
mkdir -p "$metadata"
(cd "$root" && find . \( -type f -o -type l \) -printf '/%P\n' | sort) > "$work/package.list"
install -m 0644 "$work/package.list" "$metadata/$package.list"
printf '/etc/config/openclash\n' > "$metadata/$package.conffiles"
printf '/etc/config/openclash %s\n' "$(sha256sum "$root/etc/config/openclash" | cut -d ' ' -f 1)" > "$metadata/$package.conffiles_static"

# Populate the usual OpenWrt APK file list and triggers. An installation
# into an offline ImageBuilder root may create service links for the normal
# DISABLED_SERVICES pass. A package reinstall on a router preserves that
# device's current service enablement and optional user-provided UI files.
cat > "$work/post-install" <<'HOOK'
#!/bin/sh
[ "${IPKG_NO_SCRIPT:-}" = 1 ] && exit 0
[ -s "${IPKG_INSTROOT:-}/lib/functions.sh" ] || exit 0
. "${IPKG_INSTROOT:-}/lib/functions.sh"
export root="${IPKG_INSTROOT:-}"
export pkgname=luci-app-openclash
export PKG_UPGRADE=1
default_postinst
HOOK
cat > "$work/pre-deinstall" <<'HOOK'
#!/bin/sh
[ -s "${IPKG_INSTROOT:-}/lib/functions.sh" ] || exit 0
. "${IPKG_INSTROOT:-}/lib/functions.sh"
export root="${IPKG_INSTROOT:-}"
export pkgname=luci-app-openclash
default_prerm
HOOK

find "$root" -depth -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
packer=("$apk")
if (( EUID == 0 )); then
    chown -hR 0:0 "$root"
else
    packer=(fakeroot "$apk")
fi
destination="$work/$package-$version.apk"
deps='libc luci-compat dnsmasq-full bash curl ca-bundle ip-full ruby ruby-yaml kmod-inet-diag kmod-nft-tproxy kmod-tun unzip'
"${packer[@]}" mkpkg --sign-key "$work/openclash-private.pem" \
    --info "name:$package" --info "version:$version" --info 'arch:noarch' \
    --info "origin:$package" --info 'description:OpenClash LuCI frontend and service' \
    --info 'url:https://github.com/vernesong/OpenClash' --info 'license:MIT' \
    --info "depends:$deps" --files "$root" --output "$destination" \
    --script "post-install:$work/post-install" --script "post-upgrade:$work/post-install" \
    --script "pre-deinstall:$work/pre-deinstall"
"$apk" --keys-dir "$work/keys" verify "$destination"
install -m 0644 "$destination" "$work/keys/openclash-build-key.pem" "$out/"

PYTHONDONTWRITEBYTECODE=1 python3 - "$recipe" "$version" > "$out/openclash-sources.json" <<'PY'
import json
from pathlib import Path
import sys

recipe = Path(sys.argv[1])
sys.path.insert(0, str(recipe))
from prepare_payload import OMIT

sources = []
for line in (recipe / "sources.tsv").read_text().splitlines():
    name, ref, sha256, url, license_expression = line.split("\t")
    sources.append(dict(name=name, ref=ref, sha256=sha256, url=url, license=license_expression))
json.dump(
    {
        "sources": sources,
        "package_version": sys.argv[2],
        "omitted_files": [f"/{name}" for name in sorted(OMIT)],
        "openclash_source": "https://github.com/vernesong/OpenClash/tree/e553e82e01c697aefbe1555261a503f425e00ccd",
    },
    sys.stdout, sort_keys=True, indent=2,
)
print()
PY
