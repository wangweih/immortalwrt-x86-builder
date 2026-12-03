#!/bin/sh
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

printf 'Protected layout tests passed.\n'
public_x86_root_arg_valid 'PARTUUID=0dc6b7aa-f1d3-4187-8e12-1af73ef16483'
public_x86_root_arg_valid 'PARTUUID=3d2ab491-02'
if public_x86_root_arg_valid 'PARTUUID=3d2ab491-03'; then
    echo 'Accepted an unexpected BIOS partition number' >&2
    exit 1
fi

printf '%s\n' 'Protected layout tests passed.'
