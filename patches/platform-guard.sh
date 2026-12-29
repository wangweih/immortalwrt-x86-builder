#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Uses the OpenWrt x86 upgrade interfaces and GRUB installation mechanism.

RAMFS_COPY_BIN='grub-bios-setup'

public_x86_layout_matches() {
	awk '
		$1 !~ /^[1-9][0-9]*$/ || $2 !~ /^[1-9][0-9]*$/ || $3 !~ /^[1-9][0-9]*$/ || NF != 3 { bad = 1; next }
		FILENAME == ARGV[1] {
			if ($1 in disk_start) bad = 1
			disk_start[$1] = $2
			disk_size[$1] = $3
			next
		}
		{
			if (($1 != 1 && $1 != 2) || $1 in seen ||
			    !($1 in disk_start) || disk_start[$1] != $2 || disk_size[$1] != $3) bad = 1
			seen[$1] = 1
		}
		END {
			if (!(1 in seen) || !(2 in seen) || disk_start[1] + disk_size[1] > disk_start[2]) bad = 1
			for (part in disk_start)
				if (part > 2 && disk_start[part] < disk_start[2] + disk_size[2]) bad = 1
			exit bad
		}
	' "$1" "$2"
}

public_x86_root_arg_valid() {
	printf '%s\n' "$1" |
		grep -Eq '^PARTUUID=([a-fA-F0-9]{8}-02|[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12})$'
}

public_x86_check_backup() {
	local archive="$1" bytes
	[ -f "$archive" ] && [ -s "$archive" ] || {
		v 'Refusing upgrade: the configuration backup is missing or empty.'
		return 1
	}
	bytes="$(wc -c < "$archive")" || return 1
	[ "$bytes" -le 16777216 ] || {
		v 'Refusing upgrade: the configuration backup exceeds 16 MiB.'
		return 1
	}
	# GNU tar may report success for a stream shorter than one tar block.
	gzip -t "$archive" && (set -o pipefail; tar -tzf "$archive" |
		awk 'NF { found = 1 } END { exit !found }') || {
		v 'Refusing upgrade: the configuration backup is not a valid tar.gz archive.'
		return 1
	}
}

public_x86_stream_covers() {
	local image="$1" required_bytes="$2" block_size=262144 record_log records
	# The image builder aligns partitions to 256 KiB. Complete blocks prove
	# the minimum size without processing every byte in BusyBox wc.
	[ "$((required_bytes % block_size))" -eq 0 ] || return 1
	record_log="$(set -o pipefail; { get_image "$image" |
		LC_ALL=C dd of=/dev/null bs="$block_size" iflag=fullblock; } 2>&1)" || return 1
	records="$(printf '%s\n' "$record_log" |
		awk '/^[0-9]+[+][0-9]+ records in$/ { sub(/[+].*/, "", $1); print $1 }')"
	[ -n "$records" ] && [ "$records" -ge "$((required_bytes / block_size))" ]
}

public_x86_prepare() {
	local image="$1" work="$2" boot_sector="$2/header"
	local target_map="/tmp/partmap.${work##*/}-disk"
	local image_map="/tmp/partmap.${work##*/}-image"
	local disk_gpt=0 image_gpt=0 part table start sectors boot_start boot_size root_start root_size

	export_bootdevice && export_partdevice public_x86_disk 0 &&
		export_partdevice public_x86_boot 1 && export_partdevice public_x86_root 2 || return 1
	[ "$(cat "/sys/class/block/$public_x86_disk/queue/logical_block_size")" = 512 ] || return 1
	public_x86_root_arg="$(cmdline_get_var root)"
	public_x86_root_arg_valid "$public_x86_root_arg" || return 1

	case "$(get_magic_word "$image")" in
		eb48|eb63) ;;
		*) return 1 ;;
	esac
	get_image "$image" | dd bs=512 iflag=fullblock count=63 of="$boot_sector" 2>/dev/null || return 1
	[ "$(wc -c < "$boot_sector")" -eq $((63 * 512)) ] || return 1
	for table in "/dev/$public_x86_disk" "$boot_sector"; do
		[ "$(hexdump -v -n 2 -s 510 -e '2/1 "%02x"' "$table")" = 55aa ] || return 1
	done
	part_magic_efi "/dev/$public_x86_disk" && disk_gpt=1
	part_magic_efi "$boot_sector" && image_gpt=1
	[ "$disk_gpt" = "$image_gpt" ] || return 1
	public_x86_gpt="$disk_gpt"
	(
		trap 'rm -f "$target_map" "$image_map"' EXIT
		get_partitions "/dev/$public_x86_disk" "${target_map#/tmp/partmap.}"
		get_partitions "$boot_sector" "${image_map#/tmp/partmap.}"
		[ -s "$target_map" ] && [ -s "$image_map" ] || exit 1
		public_x86_layout_matches "$target_map" "$image_map" && cp "$image_map" "$work/map"
	) || return 1
	[ -s "$work/map" ] || return 1

	while read -r part start sectors; do
		case "$part" in
			1)
				part="$public_x86_boot"
				boot_start="$start"
				boot_size="$sectors"
				;;
			2)
				part="$public_x86_root"
				root_start="$start"
				root_size="$sectors"
				;;
			*) return 1 ;;
		esac
		[ "$(cat "/sys/class/block/$part/start")" -eq "$start" ] &&
			[ "$(cat "/sys/class/block/$part/size")" -eq "$sectors" ] || return 1
	done < "$work/map"
	[ "$root_size" -eq 8388608 ] || return 1
	# The upstream table parser returns only the first 15 GPT entries.
	# Check all kernel-visible partitions, including the GPT boot stub.
	for part in "/sys/class/block/$public_x86_disk"/*/partition; do
		[ -f "$part" ] || continue
		case "$(cat "$part")" in 1|2) continue ;; esac
		start="$(cat "${part%/partition}/start")" || return 1
		sectors="$(cat "${part%/partition}/size")" || return 1
		if [ "$start" -lt "$((boot_start + boot_size))" ] &&
			[ "$((start + sectors))" -gt "$boot_start" ]; then
			return 1
		fi
		if [ "$start" -lt "$((root_start + root_size))" ] &&
			[ "$((start + sectors))" -gt "$root_start" ]; then
			return 1
		fi
	done
	public_x86_required_bytes="$(((root_start + root_size) * 512))"
	get_image "$image" | dd bs=512 iflag=fullblock skip="$root_start" count=3 of="$work/root" 2>/dev/null || return 1
	[ "$(hexdump -v -n 2 -s 1080 -e '2/1 "%02x"' "$work/root")" = 53ef ]
}

platform_check_image() (
	local work
	[ "$#" -eq 1 ] || return 1
	work="$(busybox mktemp -d /tmp/public-x86.XXXXXX)" || return 1
	trap 'rm -rf "$work"' EXIT
	public_x86_prepare "$1" "$work" || {
		v 'Refusing upgrade: firmware or disk does not match the 4 GiB public x86 layout.'
		return 1
	}
)

public_x86_write_partition() {
	local image="$1" device="$2" start="$3" sectors="$4"
	v "Writing firmware partition /dev/$device..."
	get_image "$image" | dd of="/dev/$device" ibs=512 obs=1M iflag=fullblock skip="$start" count="$sectors" conv=fsync
}

public_x86_update_boot() (
	local work="$1" parttype=ext4 config
	[ "$public_x86_gpt" = 0 ] || parttype=vfat
	mkdir "$work/boot" || return 1
	mount -t "$parttype" -o rw,noatime "/dev/$public_x86_boot" "$work/boot" || return 1
	trap 'umount "$work/boot"' EXIT
	config="$work/boot/boot/grub/grub.cfg"
	[ "$(grep -c 'root=PARTUUID=' "$config")" -eq 2 ] || return 1
	sed -i "s/root=PARTUUID=[a-fA-F0-9-]\+/root=$public_x86_root_arg/g" "$config" || return 1

	if [ "$public_x86_gpt" = 0 ]; then
		printf '(hd0) /dev/%s\n' "$public_x86_disk" > "$work/device.map" || return 1
		grub-bios-setup -m "$work/device.map" -d "$work/boot/boot/grub" \
			-r hd0,msdos1 "/dev/$public_x86_disk" || return 1
	fi
	sync && umount "$work/boot" || return 1
	trap - EXIT
)

platform_do_upgrade() (
	local work part start sectors public_x86_disk public_x86_boot public_x86_root
	local public_x86_root_arg public_x86_gpt public_x86_required_bytes

	[ "${UPGRADE_OPT_SAVE_PARTITIONS:-0}" = 1 ] || {
		v 'Refusing upgrade: partition preservation is required.'
		return 1
	}
	work="$(busybox mktemp -d /tmp/public-x86.XXXXXX)" || return 1
	trap 'rm -rf "$work"' EXIT
	public_x86_prepare "$1" "$work" || {
		v 'Refusing upgrade: firmware or disk layout changed after preflight.'
		return 1
	}
	if [ -n "$UPGRADE_BACKUP" ]; then
		public_x86_check_backup "$UPGRADE_BACKUP" || return 1
	fi

	# procd also invokes platform_check_image synchronously over ubus. Check
	# the full CRC and size here before writes to keep both preflight calls short.
	public_x86_stream_covers "$1" "$public_x86_required_bytes" || {
		v 'Refusing upgrade: the firmware stream is corrupt or shorter than its partition table.'
		return 1
	}

	while read -r part start sectors; do
		case "$part" in
			1)
				public_x86_write_partition "$1" "$public_x86_boot" "$start" "$sectors" &&
					public_x86_update_boot "$work" || return 1
				;;
			2) public_x86_write_partition "$1" "$public_x86_root" "$start" "$sectors" || return 1 ;;
			*) return 1 ;;
		esac
	done < "$work/map"
)

platform_copy_config() (
	local partdev parttype=ext4 target
	# The write stage uses a subshell, so resolve the boot disk again here.
	export_bootdevice && export_partdevice partdev 1 || return 1
	part_magic_fat "/dev/$partdev" && parttype=vfat
	mount -t "$parttype" -o rw,noatime "/dev/$partdev" /mnt || return 1
	trap 'umount /mnt' EXIT
	target="/mnt/$BACKUP_FILE"
	cp -af "$UPGRADE_BACKUP" "$target.new" && sync &&
		mv -f "$target.new" "$target" && sync && umount /mnt || return 1
	trap - EXIT
)
