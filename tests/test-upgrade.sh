#!/usr/bin/env bash
set -eu

cd "$(dirname "$0")/.."
. ./patches/platform-guard.sh

sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
disk="$sandbox/disk"
image="$sandbox/image"

printf '1 512 65536\n2 66048 8388608\n' >"$image"
cp "$image" "$disk"
public_x86_layout_matches "$disk" "$image"
printf '3 8500000 2000000\n' >>"$disk"
public_x86_layout_matches "$disk" "$image"

must_refuse() {
    if public_x86_layout_matches "$disk" "$image"; then
        printf 'Layout unexpectedly accepted: %s\n' "$1" >&2
        exit 1
    fi
}

printf '1 512 65536\n2 66048 4194304\n' >"$image"
must_refuse 'smaller root partition'
printf '1 512 65536\n2 66048 8388608\n3 8500000 2000000\n' >"$image"
must_refuse 'image containing a data partition'
printf '1 512 65536\n2 66048 8388608\n' >"$image"
printf '1 512 65536\n2 66048 8388608\n3 8400000 2000000\n' >"$disk"
must_refuse 'extra partition overlaps root'
printf '1 512 65536\n2 66048 8388608\n2 8500000 2000000\n' >"$disk"
must_refuse 'duplicate target partition number'
: >"$disk"
must_refuse 'missing target partition map'

public_x86_root_arg_valid 'PARTUUID=0dc6b7aa-f1d3-4187-8e12-1af73ef16483'
public_x86_root_arg_valid 'PARTUUID=3d2ab491-02'
if public_x86_root_arg_valid 'PARTUUID=3d2ab491-03'; then
    echo 'Accepted an unexpected BIOS partition number' >&2
    exit 1
fi

printf '%s\n' 'Protected layout tests passed.'

# Exercise the full staged read, including bytes beyond the last full block.
get_image() {
    gzip -dc "$1"
}

dd if=/dev/zero bs=262144 count=2 of="$sandbox/payload" 2>/dev/null
gzip -c "$sandbox/payload" >"$sandbox/exact.gz"
public_x86_stream_covers "$sandbox/exact.gz" 524288

printf x >>"$sandbox/payload"
gzip -c "$sandbox/payload" >"$sandbox/extra.gz"
public_x86_stream_covers "$sandbox/extra.gz" 524288

must_reject_stream() {
    if public_x86_stream_covers "$1" 524288; then
        printf 'Incomplete or corrupt stream unexpectedly accepted: %s\n' "$1" >&2
        exit 1
    fi
}

dd if="$sandbox/payload" bs=262144 count=1 of="$sandbox/short" 2>/dev/null
printf x >>"$sandbox/short"
gzip -c "$sandbox/short" >"$sandbox/short.gz"
must_reject_stream "$sandbox/short.gz"

compressed_size="$(wc -c <"$sandbox/exact.gz")"
dd if="$sandbox/exact.gz" bs=1 count="$((compressed_size - 1))" of="$sandbox/truncated.gz" 2>/dev/null
must_reject_stream "$sandbox/truncated.gz"

{
    dd if="$sandbox/exact.gz" bs=1 count="$((compressed_size - 8))" 2>/dev/null
    dd if=/dev/zero bs=4 count=1 2>/dev/null
    dd if="$sandbox/exact.gz" bs=1 skip="$((compressed_size - 4))" 2>/dev/null
} >"$sandbox/bad-crc.gz"
must_reject_stream "$sandbox/bad-crc.gz"

printf 'Upgrade stream integrity tests passed.\n'

# Keep the actual writer's safety gate executable without accessing a real disk.
(
    UPGRADE_OPT_SAVE_PARTITIONS=1
    UPGRADE_BACKUP=
    busybox() { "$@"; }
    v() { :; }
    public_x86_prepare() {
        public_x86_required_bytes=524288
        public_x86_boot=mock-boot
        public_x86_root=mock-root
        printf '1 512 512\n2 1024 1024\n' >"$2/map"
    }
    public_x86_update_boot() { :; }
    public_x86_write_partition() {
        printf '%s\n' "$2" >>"$sandbox/writes"
    }

    platform_check_image "$sandbox/exact.gz"
    if platform_do_upgrade "$sandbox/bad-crc.gz"; then
        printf 'Actual upgrade accepted a gzip stream with bad CRC.\n' >&2
        exit 1
    fi
    test ! -e "$sandbox/writes"

    tar -czf "$sandbox/backup.tar.gz" -C "$sandbox" payload
    printf 'not a tar archive' | gzip >"$sandbox/non-tar.gz"
    dd if=/dev/urandom of="$sandbox/large-file" bs=1048576 count=16 2>/dev/null
    tar -czf "$sandbox/large-backup" -C "$sandbox" large-file
    test "$(wc -c <"$sandbox/large-backup")" -gt 16777216
    : >"$sandbox/empty-backup"
    tar -czf "$sandbox/no-members.gz" -T /dev/null
    for backup in missing-backup empty-backup large-backup bad-crc.gz non-tar.gz no-members.gz; do
        UPGRADE_BACKUP="$sandbox/$backup"
        if platform_do_upgrade "$sandbox/exact.gz" 2>/dev/null; then
            printf 'Upgrade accepted invalid configuration backup: %s\n' "$backup" >&2
            exit 1
        fi
        test ! -e "$sandbox/writes"
    done
    UPGRADE_BACKUP="$sandbox/backup.tar.gz"
    platform_do_upgrade "$sandbox/exact.gz"
    printf 'mock-boot\nmock-root\n' >"$sandbox/expected-writes"
    cmp -s "$sandbox/expected-writes" "$sandbox/writes"
)

printf 'Upgrade checks run before either partition write.\n'
