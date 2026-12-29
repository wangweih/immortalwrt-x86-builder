#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail

if [[ $# != 2 || ! $2 =~ ^[0-9a-f]{12}$ ]]; then
    printf 'Usage: %s IMAGEBUILDER_DIR BUILD_ID (12 lowercase hex digits)\n' "$0" >&2
    exit 2
fi

project_dir=$(cd "$(dirname "$0")/.." && pwd)
builder=$(cd "$1" && pwd)
build_id=$2
modules=/usr/lib/grub/x86_64-efi
efi=$(find "$builder/staging_dir" -path '*/image/grub2/bootx64.efi' -type f)
[[ -f "$efi" && -f "$modules/regexp.mod" ]]
command -v grub-mkimage >/dev/null
command -v sgdisk >/dev/null

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat >"$work/grub-early.cfg" <<'GRUB'
regexp --set=1:boot_part '^[(]([^)]+)[)]' "${fw_path}${cmdpath}"
set root="${boot_part}"
set prefix="(${root})/boot/grub"
configfile "${prefix}/grub.cfg"
GRUB

# Ubuntu exposes the EFI launch path as fw_path, while upstream uses cmdpath.
# Select that partition even when multiple disks have GRUB and share a label.
# Embedded config uses the pre-normal parser: delimit variable names explicitly.
grub-mkimage -O x86_64-efi -d "$modules" -c "$work/grub-early.cfg" \
    -p /boot/grub -o "$work/bootx64.efi" \
    boot configfile fat linux normal part_gpt regexp serial terminal test reboot efi_gop
install -m 0644 "$work/bootx64.efi" "$efi"

# Place per-build identities after the upstream defaults in include/image.mk.
# ptgen derives root partition UUID by changing the disk GUID's 00 suffix to 02.
python3 - "$builder" "$build_id" <<'PY'
from pathlib import Path
import sys

builder, build_id = Path(sys.argv[1]), sys.argv[2]
image_dir = builder / "target/linux/x86/image"
gen_image = builder / "scripts/gen_image_generic.sh"
stock_sysupgrade = list(builder.glob("build_dir/target-*/root-x86/sbin/sysupgrade"))
if len(stock_sysupgrade) != 1:
    raise SystemExit("Expected one sysupgrade script in the audited package root")
sysupgrade = stock_sysupgrade[0].read_text()
makefile = image_dir / "Makefile"
config = image_dir / "grub-efi.cfg"
text = makefile.read_text()
menu = config.read_text()
generator = gen_image.read_text()

def replace_once(value, old, new):
    if value.count(old) != 1:
        raise SystemExit(f"Unsupported upstream x86 image recipe: expected one {old!r}")
    return value.replace(old, new, 1)

text = replace_once(
    text,
    "include $(INCLUDE_DIR)/image.mk\n",
    "include $(INCLUDE_DIR)/image.mk\n"
    f"IMG_PART_SIGNATURE := {build_id[:8]}\n"
    f"IMG_PART_DISKGUID := 74f4c6a2-181d-4c65-80{build_id[:2]}-{build_id[2:]}00\n",
)
text = replace_once(
    text,
    'PADDING="1" SIGNATURE="$(IMG_PART_SIGNATURE)"',
    'KERNELPARTTYPE="$(if $(filter $(1),efi),ef,83)" '
    'PADDING="1" SIGNATURE="$(IMG_PART_SIGNATURE)"',
)
menu = replace_once(menu, "search -l kernel -s root\n", "")
# Keep the candidate invisible to older media that searches globally for "kernel".
generator = replace_once(
    generator,
    "mkfs.fat --invariant -n kernel -C",
    f"mkfs.fat --invariant -n X86{build_id[:8].upper()} -C",
)
# The stock generator allocates the trailing sectors without a secondary GPT.
generator = replace_once(
    generator,
    'rm -f "$OUTPUT.kernel"\n',
    'rm -f "$OUTPUT.kernel"\n'
    'if [ -n "$GUID" ]; then\n'
    '    sgdisk --move-second-header "$OUTPUT"\n'
    '    LC_ALL=C sgdisk --verify "$OUTPUT" | grep -q "^No problems found"\n'
    'fi\n',
)
# SAVE_PARTITIONS is a CLI-local option. Reject erasing layouts here, after
# backup and restore commands have returned and before the image validator runs.
validation_start = "type platform_check_image >/dev/null 2>/dev/null || {\n"
sysupgrade = replace_once(
    sysupgrade,
    validation_start,
    '[ "$SAVE_PARTITIONS" = 1 ] || {\n'
    '\techo "Refusing upgrade: partition preservation is required." >&2\n'
    '\texit 1\n'
    '}\n\n'
    + validation_start,
)
# LuCI runs --test before showing the flash confirmation dialog. Exercise
# the same archive creation and limits there, using a private scratch copy.
backup_start = 'if [ -n "$CONF_IMAGE" ]; then\n'
sysupgrade = replace_once(
    sysupgrade,
    backup_start,
    """if [ "$TEST" -eq 1 ]; then
	backup_check_dir="$(busybox mktemp -d /tmp/public-x86-backup.XXXXXX)" || exit 1
	trap 'rm -rf "$backup_check_dir"' EXIT
	CONF_TAR="$backup_check_dir/sysupgrade.tgz"
	CONFFILES="$backup_check_dir/conffiles"
fi

""" + backup_start,
)
sysupgrade = replace_once(
    sysupgrade,
    'get_image "$CONF_IMAGE" "cat" > "$CONF_TAR"',
    'if ! [ "$CONF_IMAGE" -ef "$CONF_TAR" ]; then\n'
    '\t\tget_image "$CONF_IMAGE" "cat" > "$CONF_TAR" || exit 1\n'
    '\tfi',
)
sysupgrade = replace_once(
    sysupgrade,
    '[ $TEST -eq 1 ] || create_backup_archive "$CONF_TAR" || exit',
    'create_backup_archive "$CONF_TAR" || exit 1',
)
test_exit = 'if [ $TEST -eq 1 ]; then\n\texit 0\nfi\n'
sysupgrade = replace_once(
    sysupgrade,
    test_exit,
    'if [ "$SAVE_CONFIG" -eq 1 ]; then\n'
    '\tpublic_x86_check_backup "$CONF_TAR" || exit 1\n'
    'fi\n\n' + test_exit,
)
sysupgrade_overlay = builder / "public-files/sbin/sysupgrade"
sysupgrade_overlay.parent.mkdir(parents=True, exist_ok=True)
sysupgrade_overlay.write_text(sysupgrade)
sysupgrade_overlay.chmod(0o755)

makefile.write_text(text)
config.write_text(menu)
gen_image.write_text(generator)
PY

install -D -m 0755 "$project_dir/patches/platform-guard.sh" \
    "$builder/public-files/lib/upgrade/platform.sh"
install -D -m 0755 "$project_dir/patches/do_stage2" \
    "$builder/public-files/lib/upgrade/do_stage2"
