#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
project=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$project"
out=$(realpath -m "${1:-dist}")
mkdir -p "$out"
if [[ -n $(find "$out" -mindepth 1 -print -quit) ]]; then
    echo "Use an empty output directory." >&2
    exit 1
fi
work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/immortalwrt-public.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
fetch() {
    curl --proto '=https' --proto-redir '=https' --location --fail --silent --show-error \
        --retry 3 --connect-timeout 20 --max-time 1800 --output "$2" "$1"
}

series=$(cat config/series)
[[ $series =~ ^[0-9]{2}\.[0-9]{2}$ ]]
home_url=https://downloads.immortalwrt.org/releases
version=${IMMORTALWRT_VERSION:-}
if [[ -z $version ]]; then
    fetch "$home_url/" "$work/releases.html"
    version=$(python3 scripts/release.py latest-x86 "$work/releases.html" "$series")
fi
[[ $version == "$series".* && $version =~ ^[0-9]{2}\.[0-9]{2}\.[0-9]+$ ]]
base_url="$home_url/$version/targets/x86/64"
echo "Using ImmortalWrt $version x86/64"
for filename in sha256sums sha256sums.sig; do
    fetch "$base_url/$filename" "$work/$filename"
done
key=(config/*.pub)
test "${#key[@]}" -eq 1
python3 scripts/release.py signature "${key[0]}" "$work/sha256sums.sig" "$work/sha256sums"

ib="immortalwrt-imagebuilder-$version-x86-64.Linux-x86_64"
sdk=$(awk -v v="$version" '$2 ~ ("^\\*immortalwrt-sdk-" v "-x86-64_.*\\.Linux-x86_64\\.tar\\.zst$") { print substr($2,2) }' "$work/sha256sums")
[[ $sdk =~ ^immortalwrt-sdk-[0-9]+\.[0-9]+\.[0-9]+-x86-64_[a-zA-Z0-9_.+-]+\.Linux-x86_64\.tar\.zst$ ]]
metadata=(profiles.json feeds.buildinfo config.buildinfo)
archive_cache=${IMMORTALWRT_DOWNLOADS:-$work/cache}
mkdir -p "$archive_cache"
for filename in "$ib.tar.zst" "$sdk" "${metadata[@]}"; do
    if [[ -s $archive_cache/$filename ]] &&
       python3 scripts/release.py checksums "$work/sha256sums" "$archive_cache/$filename"; then
        cp "$archive_cache/$filename" "$work/$filename"
    else
        echo "Fetching verified input $filename"
        fetch "$base_url/$filename" "$work/$filename"
        python3 scripts/release.py checksums "$work/sha256sums" "$work/$filename"
        case $filename in
            *.tar.zst) cp "$work/$filename" "$archive_cache/$filename" ;;
        esac
    fi
done

tar -I zstd -xf "$work/$ib.tar.zst" -C "$work"
tar -I zstd -xf "$work/$sdk" -C "$work"
bash scripts/build-istore.sh "$work/${sdk%.tar.zst}" "$work/istore"
bash scripts/build-openclash.sh "$work/${sdk%.tar.zst}" "$work/openclash"
rm -rf "$work/${sdk%.tar.zst}" "$work/$sdk"

builder="$work/$ib"
readarray -t custom_apks < <(find "$work/istore" "$work/openclash" -maxdepth 1 -name '*.apk' -type f | sort)
test "${#custom_apks[@]}" -eq 5
cp "${custom_apks[@]}" "$builder/packages"
install -m 0644 "$work/istore/istore-build-key.pem" "$builder/keys/istore-build-key.pem"
install -m 0644 "$work/openclash/openclash-build-key.pem" "$builder/keys/openclash-build-key.pem"
python3 scripts/release.py repos "$builder/repositories" "$version"
grep -qx 'CONFIG_SIGNATURE_CHECK=y' "$builder/.config"
python3 scripts/release.py pkg-pins "$builder/Makefile"

# The SDK key verifies only the in-build iStore APKs.  Do not include it
# in the trusted runtime keyring or use unsigned package installation.
packages=$(awk '!/^($|#)/ { print }' config/enhanced-packages.txt | sort -u | paste -sd ' ' -)
services=$(awk '!/^($|#)/ { print }' config/disabled-services.txt | sort -u | paste -sd ' ' -)
make -s -C "$builder" _check_keys
make -s -C "$builder" manifest PROFILE=generic PACKAGES="$packages" >"$work/manifest.log" 2>&1 || {
    tail -n 150 "$work/manifest.log" >&2
    exit 1
}

inspect_packages() {
    local rootfs
    local roots=("$builder"/build_dir/target-*/root-x86)
    test "${#roots[@]}" -eq 1
    rootfs="${roots[0]}"
    "$builder/staging_dir/host/bin/apk" --no-network --root "$rootfs" --arch x86_64 \
        query --format json --fields name,version,license,origin,url,commit,arch --installed '*' \
        >"$work/apk-inventory.json"
    python3 scripts/release.py package-audit "$work/apk-inventory.json" config/license-exceptions.json "$rootfs/lib/apk/db/installed"
}
inspect_packages >"$out/packages.json"
echo "Resolved and audited $(jq length "$out/packages.json") APK packages"
jq -er '.[] | [.name,.version] | join(" - ")' "$out/packages.json" >"$out/firmware.manifest"

cp "$work/istore/istore-sources.json" "$work/openclash/openclash-sources.json" "$out/"
export HOME_BUILD="$work" BUILD_VERSION="$version" BUILD_URL="$base_url" BUILD_IMAGEBUILDER="$ib.tar.zst" BUILD_SDK="$sdk" BUILD_OUT="$out"
python3 - <<'PY' >"$out/build-lock.json"
import hashlib
import json
import os
from pathlib import Path
import subprocess

work = Path(os.environ['HOME_BUILD'])
out = Path(os.environ['BUILD_OUT'])
checksums = dict((pattern.strip(' *'), checksum) for checksum, pattern in (
    line.split(maxsplit=1) for line in (work / 'sha256sums').read_text().splitlines() if line
))
profile = json.loads((work / 'profiles.json').read_text())
revision = profile['version_code'].split('-', 1)[1]
build_files = subprocess.check_output([
    'git', 'ls-files', '-z', 'config', 'files', 'packages', 'patches', 'scripts'
]).split(b'\0')
builder_digest = {}
for raw in filter(None, build_files):
    path = os.fsdecode(raw)
    if path in ('scripts/test-images.sh', 'scripts/publish.sh'):
        continue
    builder_digest[path] = hashlib.sha256(Path(path).read_bytes()).hexdigest()

print(json.dumps({
    'upstream_version': os.environ['BUILD_VERSION'],
    'target': 'x86/64',
    'upstream_release': os.environ['BUILD_URL'],
    'upstream_revision': profile['version_code'],
    'upstream_source': 'https://github.com/immortalwrt/immortalwrt/tree/' + revision,
    'official_inputs': {name: checksums[name] for name in (
        os.environ['BUILD_IMAGEBUILDER'], os.environ['BUILD_SDK'],
        'profiles.json', 'feeds.buildinfo', 'config.buildinfo'
    )},
    'feeds': (work / 'feeds.buildinfo').read_text().splitlines(),
    'kernel': next(item['version'] for item in json.loads((out / 'packages.json').read_text())
                   if item['name'] == 'kernel'),
    'package_inventory_sha256': hashlib.sha256((out / 'packages.json').read_bytes()).hexdigest(),
    'builder_files': builder_digest,
    'istore': json.loads((out / 'istore-sources.json').read_text()),
    'openclash': json.loads((out / 'openclash-sources.json').read_text()),
    'mihomo': json.loads(Path('config/mihomo.json').read_text()),
    'gdisk_package': subprocess.check_output(
        ['dpkg-query', '-W', '-f=${Version}', 'gdisk'], text=True
    ).strip(),
    'grub_efi_package': subprocess.check_output(
        ['dpkg-query', '-W', '-f=${Version}', 'grub-efi-amd64-bin'], text=True
    ).strip(),
}, indent=2, sort_keys=True))
PY
build_digest=$(python3 scripts/release.py id "$out/build-lock.json")
build_id=${build_digest:0:12}
printf '%s\n' "$version-$build_id" >"$out/build-version"
printf 'Source revision: %s\n' "$(git rev-parse HEAD)" >"$out/build-source.txt"

bash scripts/prepare-imagebuilder.sh "$builder" "$build_id"
# ImageBuilder drops MAKEFLAGS before invoking its inner image target.
for setting in TARGET_ROOTFS_SQUASHFS TARGET_ROOTFS_TARGZ ISO_IMAGES QCOW2_IMAGES VDI_IMAGES VMDK_IMAGES VHDX_IMAGES; do
    sed -i "s/^CONFIG_$setting=y/# CONFIG_$setting is not set/" "$builder/.config"
done
install -d "$builder/public-files"
cp -a files/. "$builder/public-files/"
install -D -m 0644 config/disabled-services.txt "$builder/public-files/usr/share/public-enhanced/optional-services"
install -d "$builder/public-files/etc/openclash/core" "$builder/public-files/usr/lib/openclash"
mihomo_url=$(jq -er .binary config/mihomo.json)
mihomo_sha=$(jq -er .sha256 config/mihomo.json)
fetch "$mihomo_url" "$work/mihomo.gz"
echo "$mihomo_sha  $work/mihomo.gz" | sha256sum --check --status
gzip -dc "$work/mihomo.gz" >"$builder/public-files/usr/lib/openclash/clash_meta"
chmod 0755 "$builder/public-files/usr/lib/openclash/clash_meta"
# The OpenClash upgrade backup covers /etc/openclash. Store only the
# compatibility link there; the executable is replaced with the firmware.
ln -s /usr/lib/openclash/clash_meta "$builder/public-files/etc/openclash/core/clash_meta"
printf '%s\n' "$version-$build_id" >"$builder/public-files/etc/public-enhanced-release"

mkdir "$work/images"
# The upstream manifest target has already installed the audited closure in
# TARGET_DIR. Continue with the same ImageBuilder stages without resolving it again.
if ! make -C "$builder" -j2 prepare_rootfs USER_PROFILE=DEVICE_generic \
    USER_FILES="$builder/public-files" DISABLED_SERVICES="$services" >"$work/prepare.log" 2>&1; then
    tail -n 160 "$work/prepare.log" >&2
    exit 1
fi
rootfs=("$builder"/build_dir/target-*/root-x86)
ln -sf ../init.d/mesh-tuning "${rootfs[0]}/etc/rc.d/S99mesh-tuning"
python3 packages/tailscale/patch_luci.py "${rootfs[0]}"
TAILSCALE_TEST_ROOT="${rootfs[0]}" python3 -B packages/tailscale/test_patch.py
python3 scripts/release.py image-audit "${rootfs[0]}"
echo "Prepared root filesystem passed file audit. Writing disk images."
sed -i 's|/bin/gzip -f -9n -c \$@ \$(1)|/bin/gzip -f -6n -c \$@ \$(1)|' "$builder/include/image-commands.mk"
if ! make -C "$builder" -j2 build_image USER_PROFILE=DEVICE_generic \
    CONFIG_TARGET_ROOTFS_PARTSIZE=4096 BIN_DIR="$work/images" \
    IMAGES='combined.img.gz combined-efi.img.gz' >"$work/image.log" 2>&1; then
    tail -n 160 "$work/image.log" >&2
    exit 1
fi
inspect_packages >"$work/final-packages.json"
cmp "$out/packages.json" "$work/final-packages.json"

for format in combined-efi combined; do
    images=("$work/images"/*-generic-ext4-"$format".img.gz)
    test "${#images[@]}" -eq 1
    gzip -t "${images[0]}"
    mv "${images[0]}" "$out/immortalwrt-$version-$build_id-x86-64-generic-ext4-$format.img.gz"
done
cp "$work/feeds.buildinfo" "$work/config.buildinfo" "$out/"
cp "$work/sha256sums" "$out/upstream-sha256sums"
cp "$work/sha256sums.sig" "$out/upstream-sha256sums.sig"
install -m 0755 files/usr/sbin/upgrade-x86 "$out/upgrade-x86.sh"
(
    cd "$out"
    find . -maxdepth 1 -type f -printf '%P\0' | sort -z | xargs -0 sha256sum
) >"$work/SHA256SUMS"
mv "$work/SHA256SUMS" "$out/SHA256SUMS"
echo "Built $version-$build_id"
