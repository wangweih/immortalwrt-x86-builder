#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
if (( $# != 2 )); then
    echo "Usage: $0 EFI_IMG_GZ BIOS_IMG_GZ" >&2
    exit 2
fi
work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/audit-images.XXXXXXXX")
loop=
cleanup() {
    if mountpoint -q "$work/root"; then sudo umount "$work/root"; fi
    if [[ -n $loop ]]; then sudo losetup -d "$loop"; fi
    rm -rf -- "$work"
}
trap cleanup EXIT
mkdir "$work/root"

for image in "$@"; do
    gzip -dc "$image" | dd of="$work/disk.raw" bs=4M conv=sparse status=none
    loop=$(sudo losetup --find --show --read-only --partscan "$work/disk.raw")
    sudo udevadm settle
    sudo mount -t ext4 -o ro,noload "${loop}p2" "$work/root"
    sudo python3 scripts/release.py image-audit "$work/root"
    sudo umount "$work/root"
    sudo losetup -d "$loop"
    loop=
    rm "$work/disk.raw"
    echo "Image content audit passed for $(basename "$image")"
done
