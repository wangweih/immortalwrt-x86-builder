#!/usr/bin/env python3
"""Rehearse the standalone helper on an isolated UEFI/NVMe guest with synthetic data."""
import argparse
from pathlib import Path
import re
import shlex
import struct
import subprocess
import tempfile
import uuid
import zlib

import vm


HERE = Path(__file__).resolve().parent
HELPER = HERE.parents[1] / "files/usr/sbin/upgrade-x86"
SECTORS = 28131328
DATA_START = 8456192
# Only the upgrade implementation from the legacy build tree may enter the VM.
# Never import a live device image, service configuration or a backup archive.
LEGACY = {
    "sbin/sysupgrade": "d4a6fba1a7f56bf5cdb8dbfff67196ecd6ca573dfbaa75f2e793df2c350a9d0c",
    "lib/upgrade/do_stage2": "c02b9eb1913daf4e42fb2c7a126ea10bac63791433e93c8b205e89b7040a6110",
    "lib/upgrade/platform.sh": "e908bcfa48d04edc335c124fb91e3f4ff4ceeef74948102bbdfb7673b0103bdb",
    "lib/upgrade/keep.d/n100-v1": "a8227a9f66f10516223e568697c69b5100603d7110179373f4ea0bf874e09df0",
}


class IsolatedGuest(vm.Guest):
    def qemu_command(self, serial_path):
        cmd = super().qemu_command(serial_path)
        networks = [i + 1 for i, arg in enumerate(cmd) if arg == "-netdev"]
        if len(networks) != 2 or any(not cmd[i].startswith("user,") for i in networks):
            raise RuntimeError("Unexpected QEMU networking")
        for i in networks:
            if "restrict=on" not in cmd[i].split(","):
                cmd[i] += ",restrict=on"
        return cmd


def public_image(folder):
    version = (folder / "build-version").read_text().strip()
    if not re.fullmatch(r"25\.12\.\d+-[a-f0-9]{12}", version):
        raise ValueError("Expected a public release directory")
    image = folder / f"immortalwrt-{version}-x86-64-generic-ext4-combined-efi.img.gz"
    sums = (folder / "SHA256SUMS").read_text().splitlines()
    for file in (image, folder / "firmware.manifest", folder / "build-version"):
        if not file.is_file() or f"{vm.digest(file)}  {file.name}" not in sums:
            raise ValueError(f"Invalid public asset: {file.name}")
    return image


def fixture_disk(compressed, work):
    # Expand a fresh sparse copy and relocate the backup GPT. No host disk tools
    # or loop devices are needed. The guest independently checks both GPTs.
    raw = work / "fixture.raw"
    vm.extract(compressed, raw)
    with raw.open("r+b") as disk:
        mbr = bytearray(disk.read(512))
        header = bytearray(disk.read(512))
        table = bytearray(disk.read(16384))
        if (mbr[450] != 0xee or header[:8] != b"EFI PART"
                or struct.unpack_from("<QIII", header, 72) != (2, 128, 128, zlib.crc32(table))
                or struct.unpack_from("<QQ", table, 32) != (512, 66047)
                or struct.unpack_from("<QQ", table, 160) != (66048, 8454655)
                or any(table[256:-128]) or raw.stat().st_size > DATA_START * 512):
            raise ValueError("Unexpected base GPT or partition layout")
        struct.pack_into("<I", mbr, 458, SECTORS - 1)
        struct.pack_into("<16s16sQQ", table, 256, table[128:144], uuid.uuid4().bytes_le,
                         DATA_START, SECTORS - 34)
        disk.truncate(SECTORS * 512)
        disk.seek(0)
        disk.write(mbr)
        for lba, backup, entries in ((1, SECTORS - 1, 2), (SECTORS - 1, 1, SECTORS - 33)):
            struct.pack_into("<QQQQ", header, 24, lba, backup, 34, SECTORS - 34)
            struct.pack_into("<QIII", header, 72, entries, 128, 128, zlib.crc32(table))
            struct.pack_into("<I", header, 16, 0)
            struct.pack_into("<I", header, 16, zlib.crc32(header[:92]))
            disk.seek(entries * 512)
            disk.write(table)
            disk.seek(lba * 512)
            disk.write(header)
    return raw


CHECK_DISK = """
set -eu
test "$(cat /sys/class/block/nvme0n1/device/serial | tr -d ' ')" = LAB-X86-NVME
test "$(cat /sys/class/block/nvme0n1/size)" = 28131328
test "$(cat /sys/class/block/nvme0n1p3/start)" = 8456192
test "$(cat /sys/class/block/nvme0n1p3/size)" = 19675103
sgdisk -v /dev/nvme0n1 | grep -F 'No problems found'
"""

PREPARE = r"""
test ! -e /srv/qa
mkfs.ext4 -q -E lazy_itable_init=1,lazy_journal_init=1,nodiscard /dev/nvme0n1p3
mkdir -p /srv
mount /dev/nvme0n1p3 /srv
mkdir /srv/qa
block info /dev/nvme0n1p3 >/srv/qa/data-before
uuid="$(sed -n 's/.* UUID="\([^"]*\)".*/\1/p' /srv/qa/data-before)"
test -n "$uuid"
uci set fstab.qa_data=mount
uci set fstab.qa_data.uuid="$uuid"
uci set fstab.qa_data.target=/srv
uci set fstab.qa_data.enabled=1
/etc/init.d/fstab enable
uci set system.@system[0].description='Upgrade rehearsal'
uci set luci.main.mediaurlbase=/luci-static/argon
uci commit
echo 'synthetic partition contents' >/srv/qa/sentinel
sha256sum /srv/qa/sentinel >/srv/qa/sentinel.sha256
sgdisk -i 2 /dev/nvme0n1 | awk '/Partition unique GUID:/ {print $4}' >/srv/qa/root-guid
test -s /srv/qa/root-guid
touch /usr/share/qa-old-root
/etc/init.d/mesh-tuning disable
rm -f /etc/config/mesh_tuning /etc/init.d/mesh-tuning /etc/hotplug.d/iface/95-public-mesh
rm -f /usr/sbin/mesh-tune /usr/libexec/mesh-zt-guard /usr/libexec/mesh-zt-bindings.uc
test ! -e /etc/config/mesh_tuning
"""

CHECK_RESTORE = """
test ! -e /usr/share/qa-old-root
test ! -e /etc/public-enhanced-services
test -f /etc/public-enhanced-initialized
test "$(uci get system.@system[0].description)" = 'Upgrade rehearsal'
test "$(uci get luci.main.mediaurlbase)" = /luci-static/argon
test "$(awk '$5 == "/srv" {print $3}' /proc/self/mountinfo)" = "$(cat /sys/class/block/nvme0n1p3/dev)"
sha256sum -c /srv/qa/sentinel.sha256
block info /dev/nvme0n1p3 | cmp -s /srv/qa/data-before -
sgdisk -i 2 /dev/nvme0n1 | awk '/Partition unique GUID:/ {print $4}' | cmp -s /srv/qa/root-guid -
echo 'Preserved system settings, theme, root GUID, data partition, automatic mount and sentinel'
"""


def prepare(guest, guard):
    vm.check_root(guest, "nvme0n1p2")
    guest.wait_remote("test -f /etc/public-enhanced-initialized && test -d /sys/class/net/eth1",
                      "base firmware initialization", 120)
    guest.remote(CHECK_DISK + PREPARE)
    if guard:
        for name, checksum in LEGACY.items():
            if vm.digest(guard / name) != checksum:
                raise ValueError(f"Not the expected legacy guard: {name}")
            guest.transfer(guard / name, "/" + name)
        guest.remote("""
set -eu
chmod 755 /sbin/sysupgrade /lib/upgrade/do_stage2 /lib/upgrade/platform.sh
rm -f /etc/public-enhanced-initialized /etc/public-enhanced-release /lib/upgrade/keep.d/public-enhanced
touch /etc/n100-profile-initialized
echo 'N100-v1.1' >/etc/n100-v1-release
grep -Fq 'platform_n100_layout_matches()' /lib/upgrade/platform.sh
echo 'Loaded verified v1.1 upgrade guard'
""")
    else:
        print("Using the public writer without the external legacy guard", flush=True)


def fixture(guest, phase, image):
    name = "legacy-setup.sh" if phase == "setup" else "legacy-verify.sh"
    guest.transfer(HERE / name, "/tmp/" + name)
    guest.remote(f"""
export QA_PHASE={phase} QA_STATE=/srv/qa QA_IMAGE={image} QA_HELPER=/tmp/upgrade-x86.sh
sh -eu /tmp/{name}
""", timeout=300)
    print(f"Migration assertions passed: {phase}", flush=True)


def check_candidate(guest):
    """Check the next runtime separately after the released image has passed."""
    for rel in ("usr/libexec/mesh-owners.sh", "usr/libexec/mesh-zt-guard",
                "usr/sbin/mesh-tune", "usr/sbin/router-check", "usr/sbin/upgrade-x86",
                "etc/hotplug.d/iface/95-public-mesh"):
        guest.transfer(HERE.parents[1] / "files" / rel, "/" + rel)
    guest.transfer(HERE / "legacy-owners.sh", "/tmp/legacy-owners.sh")
    guest.remote("sh -eu /tmp/legacy-owners.sh", timeout=180)


def test_upgrade(guest, target, args):
    prepare(guest, args.legacy_guard)
    image = "/tmp/" + target.name
    # Keep one verified copy across reboots for repeated offline preflight.
    guest.remote("mkdir /srv/qa/upgrade")
    for asset in (HELPER, target, target.parent / "SHA256SUMS", target.parent / "firmware.manifest"):
        name = "upgrade-x86.sh" if asset == HELPER else asset.name
        guest.transfer(asset, "/srv/qa/upgrade/" + name)
    guest.remote("ln -s /srv/qa/upgrade/* /tmp/")
    fixture(guest, "setup", image)
    if args.setup_only:
        return
    guest.remote("sync; sh /tmp/upgrade-x86.sh " + image, timeout=600)
    guest.remote("test -e /usr/share/qa-old-root && test ! -e /etc/public-enhanced-services "
                 "&& test ! -e /lib/upgrade/keep.d/public-enhanced-services")
    fixture(guest, "preflight", image)
    for phase in ("upgraded", "reboot"):
        previous = guest.remote("cat /proc/sys/kernel/random/boot_id").strip()
        command = "sh /tmp/upgrade-x86.sh --apply " + image if phase == "upgraded" else "sync; reboot"
        result = subprocess.run(guest.ssh + [command], capture_output=True, text=True, timeout=750)
        print(result.stdout, result.stderr, flush=True)
        if not vm.upgrade_dispatched(result.returncode, result.stdout, result.stderr):
            raise RuntimeError(f"Guest failed to start {phase}")
        guest.wait_remote(f'test "$(cat /proc/sys/kernel/random/boot_id)" != {shlex.quote(previous)}',
                          phase, vm.UPGRADE_REBOOT_TIMEOUT)
        vm.check_root(guest, "nvme0n1p2")
        guest.wait_remote("test -s /srv/qa/sentinel && test ! -e /etc/public-enhanced-services "
                          "&& test -f /etc/public-enhanced-initialized && /etc/init.d/mesh-tuning enabled",
                          "first-boot service restoration and /srv mount", 120)
        version = (target.parent / "build-version").read_text().strip()
        guest.remote(CHECK_DISK + CHECK_RESTORE + f'test "$(cat /etc/public-enhanced-release)" = {version}')
        guest.remote("ln -s /srv/qa/upgrade/* /tmp/")
        fixture(guest, phase, image)
    if args.check_runtime:
        check_candidate(guest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path, help="previous public release directory")
    parser.add_argument("target", type=Path, help="target public release directory")
    parser.add_argument("--legacy-guard", type=Path, help="optional legacy upgrade-preservation code directory")
    parser.add_argument("--setup-only", action="store_true")
    parser.add_argument("--check-runtime", action="store_true",
                        help="exercise candidate runtime files after stock image and reboot tests")
    parser.add_argument("--hold-on-failure", action="store_true")
    args = parser.parse_args()
    base, target = public_image(args.base), public_image(args.target)
    with tempfile.TemporaryDirectory(prefix="n100-qa-") as temp:
        work = Path(temp)
        key = work / "key"
        vm.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "isolated-vm", "-f", str(key)])
        raw = fixture_disk(base, work)
        guest = IsolatedGuest(work / "vm", raw, key, uefi=True)
        try:
            with guest:
                try:
                    test_upgrade(guest, target, args)
                except Exception as error:
                    if args.hold_on_failure:
                        print(error, "\nDebug guest:", shlex.join(guest.ssh),
                              "\nTo finish: touch", work / "stop", flush=True)
                        vm.wait_until((work / "stop").exists, "manual debug stop", 1200, guest.stopped)
                    raise
        except Exception:
            for log in sorted(guest.directory.glob("*.log")):
                print(vm.log_excerpt(log), flush=True)
            raise


if __name__ == "__main__":
    main()
