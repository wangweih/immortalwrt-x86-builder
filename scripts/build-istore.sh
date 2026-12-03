#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 ]]; then
    echo "Usage: $0 SDK_DIR OUT_DIR" >&2
    exit 2
fi
export LC_ALL=C
project=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
recipe="$project/packages/istore"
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
    curl -fSsL --proto '=https' --retry 3 --max-time 240 "$url" -o "$work/$name.tar.gz"
    printf '%s  %s\n' "$hash" "$work/$name.tar.gz" | sha256sum --check --status
    if [[ "$name" != xterm.js ]]; then
        mkdir "$work/$name"
        tar -xzf "$work/$name.tar.gz" -C "$work/$name" --strip-components=1
    fi
done < "$recipe/sources.tsv"

SOURCE_DATE_EPOCH=1789728000
export SOURCE_DATE_EPOCH
make -C "$work/luci/modules/luci-base/src" -s po2lmo
po2lmo="$work/luci/modules/luci-base/src/po2lmo"
source_dir="$work/istore/luci"
ISTORE_TEST_SOURCE="$work/istore" PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s "$recipe" -v

# This fresh key is used only to authenticate the custom APKs in ImageBuilder.
# The private half never goes into OUT_DIR or the resulting firmware.
mkdir "$work/keys"
openssl ecparam -name prime256v1 -genkey -noout -out "$work/istore-build-private.pem"
openssl pkey -in "$work/istore-build-private.pem" -pubout -out "$work/keys/istore-build-key.pem"

umask 022
stage() {
    local package=$1
    local upstream="$source_dir/$package"
    local root="$work/root/$package"
    mkdir -p "$root"
    if [[ -d "$upstream/root" ]]; then
        cp -a "$upstream/root/." "$root/"
    fi
    if [[ -d "$upstream/luasrc" ]]; then
        mkdir -p "$root/usr/lib/lua/luci"
        cp -a "$upstream/luasrc/." "$root/usr/lib/lua/luci/"
    fi
    if [[ -d "$upstream/htdocs" ]]; then
        mkdir -p "$root/www"
        cp -a "$upstream/htdocs/." "$root/www/"
    fi
    if [[ -d "$upstream/src/po" ]]; then
        local po lang
        install -d "$root/usr/lib/lua/luci/i18n"
        for lang in zh-cn zh-tw; do
            for po in "$upstream/src/po/$lang"/*.po; do
                [[ -f "$po" ]] || continue
                local filename=${po##*/}
                "$po2lmo" "$po" "$root/usr/lib/lua/luci/i18n/${filename%.po}.$lang.lmo"
            done
        done
    fi
    install -D -m 0644 "$work/istore/LICENSE" "$root/usr/share/licenses/$package/LICENSE"
}

pack() {
    local package=$1 version=$2 deps=$3 license=$4 title=$5
    local root="$work/root/$package"
    local metadata="$root/lib/apk/packages"
    local hooks="$work/hooks/$package"
    install -d "$metadata" "$hooks"
    (cd "$root" && find . \( -type f -o -type l \) -printf '/%P\n' | sort) > "$hooks/list"
    install -m 0644 "$hooks/list" "$metadata/$package.list"

    if [[ "$package" == luci-app-store ]]; then
        printf '%s\n' /etc/config/istore /etc/.app_store.id > "$metadata/$package.conffiles"
        printf '/etc/config/istore %s\n' "$(sha256sum "$root/etc/config/istore" | cut -d ' ' -f 1)" > "$metadata/$package.conffiles_static"
    fi

    cat > "$hooks/install" <<'HOOK'
[ "${IPKG_NO_SCRIPT:-}" = 1 ] && exit 0
[ -s "${IPKG_INSTROOT:-}/lib/functions.sh" ] || exit 0
. "${IPKG_INSTROOT:-}/lib/functions.sh"
export root="${IPKG_INSTROOT:-}"
default_postinst
HOOK
    cat > "$hooks/post-install" <<HOOK
#!/bin/sh
export pkgname='$package'
HOOK
    cat "$hooks/install" >> "$hooks/post-install"
    {
        printf '#!/bin/sh\nexport PKG_UPGRADE=1\n'
        tail -n +2 "$hooks/post-install"
    } > "$hooks/post-upgrade"
    cat > "$hooks/pre-deinstall" <<HOOK
#!/bin/sh
[ -s "\${IPKG_INSTROOT:-}/lib/functions.sh" ] || exit 0
. "\${IPKG_INSTROOT:-}/lib/functions.sh"
export root="\${IPKG_INSTROOT:-}"
export pkgname='$package'
default_prerm
HOOK

    find "$root" -depth -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
    local destination="$work/$package-$version.apk"
    local packer=("$apk")
    if (( EUID == 0 )); then
        chown -hR 0:0 "$root"
    else
        packer=(fakeroot "$apk")
    fi
    "${packer[@]}" mkpkg --sign-key "$work/istore-build-private.pem" \
        --info "name:$package" --info "version:$version" --info 'arch:noarch' \
        --info "origin:$package" --info "description:$title" --info "license:$license" \
        --info 'url:https://github.com/istoreos/istore' \
        --info "depends:$deps" --files "$root" --output "$destination" \
        --script "post-install:$hooks/post-install" --script "post-upgrade:$hooks/post-upgrade" \
        --script "pre-deinstall:$hooks/pre-deinstall"
    "$apk" --keys-dir "$work/keys" verify "$destination"
}

for package in taskd luci-lib-xterm luci-lib-taskd luci-app-store; do
    stage "$package"
done
taskd_root="$work/root/taskd"
install -D -m 0755 "$source_dir/taskd/files/taskd.sh" "$taskd_root/usr/libexec/taskd"
install -D -m 0755 "$source_dir/taskd/files/tasks.init" "$taskd_root/etc/init.d/tasks"
store_root="$work/root/luci-app-store"
store_version=0.2.1-r1101
mkdir -p "$store_root/www/luci-static"
cp -a "$work/istore-ui/app-store-ui/src/dist/luci-static/istore" "$store_root/www/luci-static/"
sed -i "s#\\.js\"#.js?v=$store_version\"#g" "$store_root/www/luci-static/istore/index.js"
printf '%s\n' "$store_version" > "$store_root/etc/.app_store.version"
feed_key="$source_dir/luci-app-store/src/root-apk/etc/apk/keys/istore.pem"
printf '17d39c124a39a0f0bf54601073ddb3d42bad45b40be9ad28c17e805bee04db08  %s\n' "$feed_key" | sha256sum --check --status
install -D -m 0644 "$feed_key" "$store_root/usr/share/istore/keys/istore.pem"
python3 "$recipe/patch_runtime.py" < "$store_root/bin/is-opkg" > "$work/is-opkg"
bash -n "$work/is-opkg"
install -m 0755 "$work/is-opkg" "$store_root/bin/is-opkg"
controller="$store_root/usr/lib/lua/luci/controller/store.lua"
python3 "$recipe/patch_runtime.py" controller < "$controller" > "$work/store.lua"
install -m 0644 "$work/store.lua" "$controller"
init="$store_root/etc/init.d/istore"
python3 "$recipe/patch_runtime.py" init < "$init" > "$work/istore.init"
sh -n "$work/istore.init"
install -m 0755 "$work/istore.init" "$init"
install -m 0644 "$work/istore-ui/LICENSE" "$store_root/usr/share/licenses/luci-app-store/istore-ui.LICENSE"

pack taskd 1.0.3-r1101 'libc procd script-utils coreutils coreutils-stty' MIT 'Simple Task Manager'
pack luci-lib-xterm 4.18.0-r1101 'libc luci-lua-runtime' MIT 'LuCI Xterm.js library'
pack luci-lib-taskd 1.0.26-r1101 'libc luci-lib-xterm=4.18.0-r1101 taskd=1.0.3-r1101 luci-lua-runtime' MIT 'LuCI Task library'
pack luci-app-store "$store_version" 'libc curl tar libuci-lua mount-utils luci-lib-taskd=1.0.26-r1101 luci-lua-runtime' 'MIT AND Apache-2.0' 'iStore LuCI software center'

for file in "$work"/*.apk; do
    install -m 0644 "$file" "$out/"
done
install -m 0644 "$work/keys/istore-build-key.pem" "$out/"
python3 - "$recipe/sources.tsv" "$store_version" > "$out/istore-sources.json" <<'PY'
import json
from pathlib import Path
import sys

sources = []
for line in Path(sys.argv[1]).read_text().splitlines():
    name, ref, sha256, url, license_expression = line.split("\t")
    sources.append(dict(name=name, ref=ref, sha256=sha256, url=url, license=license_expression))
base = "https://istore.istoreos.com/repo-apk"
json.dump(
    {
        "sources": sources,
        "package_version": sys.argv[2],
        "runtime_feed": {
            "base": base,
            "indexes": [f"{base}/{repo}/packages.adb" for repo in
                        ("x86_64/nas", "all/nas_luci", "all/store", "all/meta")],
            "public_key_sha256": "17d39c124a39a0f0bf54601073ddb3d42bad45b40be9ad28c17e805bee04db08",
        },
    },
    sys.stdout, sort_keys=True, indent=2,
)
print()
PY
