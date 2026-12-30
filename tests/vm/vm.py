#!/usr/bin/env python3
"""Boot and upgrade public firmware in disposable x86 QEMU guests."""
import argparse
import contextlib
import gzip
import hashlib
import os
from pathlib import Path
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
import uuid


BASELINE = (
    "https://downloads.immortalwrt.org/releases/25.12.2/targets/x86/64/"
    "immortalwrt-25.12.2-x86-64-generic-ext4-combined-efi.img.gz"
)
BASELINE_SHA256 = "63321cd582c61ce0d7cc62823b1594e3401037550e7b3a3c03c4b18c8f368545"
MIB = 1024 * 1024
# Without KVM, the guest must still decompress and verify a full 4 GiB
# stream, write the root, restore the archive and boot before SSH returns.
UPGRADE_REBOOT_TIMEOUT = 20 * 60

ANSI_CONTROL = re.compile(rb"\x1b(?:\[[0-?]*[ -/]*[@-~]|[()][0-2ABK]|[=>])")
LOGIN_PROMPT = re.compile(rb"(?:^|\n)root@[^\r\n:]+:[^\r\n#]*#[ \t]")
ACTIVATE_CONSOLE = b"Please press Enter to activate this console."
SERIAL_READY = re.compile(rb"(?:^|\n)SERIAL_READY\r*\n")


def console_state(transcript):
    plain = ANSI_CONTROL.sub(b"", transcript)
    if LOGIN_PROMPT.search(plain):
        return "shell"
    if ACTIVATE_CONSOLE in plain:
        return "activate"
    return "booting"


def inflate_sparse(compressed, destination):
    zeros = bytes(MIB)
    with gzip.GzipFile(fileobj=compressed) as source, destination.open("wb") as image:
        while chunk := source.read(MIB):
            if chunk == zeros[:len(chunk)]:
                image.seek(len(chunk), os.SEEK_CUR)
            else:
                image.write(chunk)
        image.truncate()


def extract(image, raw):
    with image.open("rb") as source:
        inflate_sparse(source, raw)


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def wait_until(probe, label, timeout, failure=lambda: False):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline and not failure():
        result = probe()
        if result:
            return result
        time.sleep(1)
    raise RuntimeError(f"Timed out waiting for {label}")


def available_ports():
    with socket.socket() as ssh, socket.socket() as http, socket.socket() as https:
        for listener in (ssh, http, https):
            listener.bind(("127.0.0.1", 0))
        return tuple(listener.getsockname()[1] for listener in (ssh, http, https))


def run(command, **options):
    return subprocess.run(command, check=True, **options)


def baseline(work):
    cached = os.environ.get("VM_BASELINE_EFI_IMG_GZ")
    archive = Path(cached) if cached else work / "official-25.12.2-efi.img.gz"
    if not cached:
        with urllib.request.urlopen(BASELINE, timeout=90) as source, archive.open("wb") as target:
            shutil.copyfileobj(source, target)
    if digest(archive) != BASELINE_SHA256:
        raise RuntimeError("Official baseline fixture SHA-256 does not match")
    return archive


def ovmf():
    code = os.environ.get("OVMF_CODE")
    variables = os.environ.get("OVMF_VARS")
    if code and variables:
        return (Path(code), Path(variables))
    for folder, code_file, variable_file in (
        ("/usr/share/OVMF", "OVMF_CODE_4M.fd", "OVMF_VARS_4M.fd"),
        ("/usr/share/OVMF", "OVMF_CODE.fd", "OVMF_VARS.fd"),
        ("/opt/homebrew/share/qemu", "edk2-x86_64-code.fd", "edk2-i386-vars.fd"),
    ):
        paths = (Path(folder, code_file), Path(folder, variable_file))
        if all(path.exists() for path in paths):
            return paths
    raise RuntimeError("OVMF not found. Install ovmf or set OVMF_CODE and OVMF_VARS")


def add_data_partition(raw):
    with raw.open("r+b") as disk:
        disk.truncate(6 * 1024 * MIB)
    run(["sgdisk", "--move-second-header", "--new=3:0:+64M", "--typecode=3:8300", str(raw)])


def partition_field(raw, number, field):
    result = run(["sgdisk", f"--info={number}", str(raw)], capture_output=True, text=True)
    for line in result.stdout.splitlines():
        if line.startswith(field + ":"):
            return line.split(":", 1)[1].strip().split()[0].lower()
    raise RuntimeError(f"Could not read GPT {field} from partition {number}")


def ptgen_guids(table, new_identity):
    numbers = [int(entry) for entry in re.findall(r"^[ \t]*(\d+)[ \t]+\d+[ \t]+\d+[ \t]", table, re.M)]
    if not {1, 2}.issubset(numbers) or any(not 0 < number <= 255 for number in numbers):
        raise RuntimeError("Unexpected GPT partition numbering in the EFI fixture")

    # ImmortalWrt's export_bootdevice reconstructs a GPT disk GUID ending in 00
    # from the root PARTUUID ending in 02. ptgen uses the slot as the final byte.
    disk = new_identity.int & ~0xFF
    return {number: str(uuid.UUID(int=disk | number)) for number in (0, *numbers)}


def distinguish_efi_copy(raw, work):
    old_root = partition_field(raw, 2, "Partition unique GUID")
    table = run(["sgdisk", "--print", str(raw)], capture_output=True, text=True).stdout
    guids = ptgen_guids(table, uuid.uuid4())
    new_root = guids[2]
    first = int(partition_field(raw, 1, "First sector"))
    volume = f"{raw}@@{first * 512}"
    menu = run(
        ["mcopy", "-i", volume, "::/boot/grub/grub.cfg", "-"], capture_output=True
    ).stdout
    changed_menu, count = re.subn(
        rb"PARTUUID=" + re.escape(old_root.encode()),
        ("PARTUUID=" + new_root).encode(),
        menu,
        flags=re.IGNORECASE,
    )
    if count < 1:
        raise RuntimeError("Public EFI fixture has no GPT root identity in its GRUB menu")
    menu_path = work / "fixture-grub.cfg"
    menu_path.write_bytes(changed_menu)
    run(["mcopy", "-o", "-i", volume, str(menu_path), "::/boot/grub/grub.cfg"])
    command = ["sgdisk", f"--disk-guid={guids[0]}"]
    partitions = {number: guid for number, guid in guids.items() if number}
    command.extend(f"--partition-guid={number}:{guid}" for number, guid in partitions.items())
    run([*command, str(raw)])
    for number, guid in partitions.items():
        if partition_field(raw, number, "Partition unique GUID") != guid:
            raise RuntimeError(f"Disposable EFI fixture did not acquire identity for GPT slot {number}")


class Guest:
    def __init__(self, work, image, key, uefi=False, secondary=None, boot_other=False, tap=None):
        self.directory = work
        self.image = image
        self.key = key
        self.uefi = uefi
        self.secondary = secondary
        self.boot_other = boot_other
        self.tap = tap
        self.ssh_port, self.http_port, self.https_port = available_ports()
        self.serial_data = bytearray()
        self.resources = contextlib.ExitStack()
        self.process = None

    def qemu_command(self, serial_path):
        nic = "virtio-net-pci" if self.uefi and not self.boot_other else "e1000"
        acceleration = ["-accel", "tcg,thread=multi"]
        if os.access("/dev/kvm", os.R_OK | os.W_OK):
            acceleration = ["-accel", "kvm", *acceleration]
        print("Starting guest", self.directory.name, "with", acceleration[1], flush=True)
        command = [
            "qemu-system-x86_64", "-machine", "q35" if self.uefi else "pc",
            *acceleration, "-cpu", "max",
            "-m", "2048", "-smp", "2", "-display", "none", "-monitor", "none",
            "-chardev", f"socket,id=uart,path={serial_path},server=on,wait=on",
            "-serial", "chardev:uart",
            "-netdev", (
                "user,id=lan,restrict=on,net=192.168.1.0/24,dhcpstart=192.168.1.100,"
                f"hostfwd=tcp:127.0.0.1:{self.ssh_port}-192.168.1.1:22,"
                f"hostfwd=tcp:127.0.0.1:{self.http_port}-192.168.1.1:80,"
                f"hostfwd=tcp:127.0.0.1:{self.https_port}-192.168.1.1:443"
            ),
            "-device", f"{nic},netdev=lan,mac=52:54:00:40:01:01",
            "-netdev", "user,id=wan,net=10.0.2.0/24",
            "-device", f"{nic},netdev=wan,mac=52:54:00:40:01:02",
        ]
        disk = str(self.image).replace(",", ",,")
        command += ["-drive", f"format=raw,if=none,id=primary,file={disk}"]
        if self.uefi:
            code, variables = ovmf()
            nvram = self.directory / "OVMF_VARS.fd"
            shutil.copyfile(variables, nvram)
            index = 2 if self.boot_other else 1
            command += [
                "-drive", f"if=pflash,format=raw,readonly=on,file={code}",
                "-drive", f"if=pflash,format=raw,file={nvram}",
                "-device", f"nvme,drive=primary,serial=LAB-X86-NVME,bootindex={index}",
            ]
        else:
            command += ["-device", "ide-hd,drive=primary,bootindex=1"]
        if self.secondary:
            disk = str(self.secondary).replace(",", ",,")
            index = 1 if self.boot_other else 2
            command += [
                "-device", "qemu-xhci,id=xhci",
                "-drive", f"format=raw,if=none,id=secondary,file={disk},snapshot=on",
                "-device", f"usb-storage,bus=xhci.0,drive=secondary,bootindex={index}",
            ]
        if self.tap:
            command += [
                "-netdev", f"tap,id=ppp,ifname={self.tap},script=no,downscript=no",
                "-device", "e1000,netdev=ppp,mac=52:54:00:40:01:03",
            ]
        return command

    def __enter__(self):
        self.directory.mkdir()
        short = Path(self.resources.enter_context(tempfile.TemporaryDirectory(prefix="wrt-")))
        serial_path = short / "uart"
        serial_log = self.resources.enter_context((self.directory / "serial.log").open("wb"))
        qemu_log = self.resources.enter_context((self.directory / "qemu.log").open("wb"))
        try:
            self.process = subprocess.Popen(
                self.qemu_command(serial_path), stdout=qemu_log, stderr=subprocess.STDOUT
            )
            self.resources.callback(self.stop_process)
            self.serial = self.resources.enter_context(socket.socket(socket.AF_UNIX))
            wait_until(serial_path.exists, "QEMU serial socket", 15, self.stopped)
            self.serial.connect(str(serial_path))
            reader = threading.Thread(target=self.read_serial, args=(serial_log,), daemon=True)
            reader.start()
            self.resources.callback(reader.join, 5)
            self.resources.callback(self.shutdown_serial)
            self.install_test_key()
            return self
        except BaseException:
            self.close()
            raise

    def stopped(self):
        return self.process.poll() is not None

    def stop_process(self):
        if self.stopped():
            return
        self.process.terminate()
        try:
            self.process.wait(timeout=8)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()

    def shutdown_serial(self):
        with contextlib.suppress(OSError):
            self.serial.shutdown(socket.SHUT_RDWR)

    def read_serial(self, log):
        with contextlib.suppress(OSError, ValueError):
            while data := self.serial.recv(4096):
                log.write(data)
                log.flush()
                self.serial_data.extend(data)

    def close(self):
        self.resources.close()

    def __exit__(self, *_):
        self.close()

    @property
    def ssh(self):
        return [
            "ssh", "-F", "/dev/null", "-i", str(self.key), "-p", str(self.ssh_port),
            "-o", "BatchMode=yes", "-o", "ConnectTimeout=4", "-o", "LogLevel=ERROR",
            "-o", "IdentitiesOnly=yes", "-o", "StrictHostKeyChecking=accept-new",
            "-o", f"UserKnownHostsFile={self.directory / 'known-hosts'}",
            "-o", "GlobalKnownHostsFile=/dev/null", "root@127.0.0.1",
        ]

    def install_test_key(self):
        key = shlex.quote(self.key.with_suffix(".pub").read_text().strip())
        command = (
            "umask 077; mkdir -p /etc/dropbear; printf '%s\\n' " + key
            + " >/etc/dropbear/authorized_keys && "
            "test -r /etc/openwrt_release && printf '%s%s\\n' SERIAL_ READY"
        )

        activated = False

        def console_ready():
            nonlocal activated
            state = console_state(bytes(self.serial_data))
            if state == "activate" and not activated:
                self.serial.sendall(b"\r")
                activated = True
            return state == "shell"

        wait_until(console_ready, "OpenWrt serial shell prompt", 145, self.stopped)
        self.serial.sendall((command + "\r").encode())
        wait_until(
            lambda: SERIAL_READY.search(bytes(self.serial_data)), "temporary SSH key provisioning",
            12, self.stopped,
        )
        self.wait_remote("true", "SSH on the isolated LAN", timeout=100)

    def remote(self, command, timeout=180):
        result = subprocess.run(
            self.ssh + ["sh -se"], input=command, capture_output=True, text=True, timeout=timeout
        )
        if result.returncode:
            raise RuntimeError(f"Guest check failed ({result.returncode}):\n{command}\n"
                               f"{result.stdout}{result.stderr}")
        if result.stdout:
            print(result.stdout, end="", flush=True)
        return result.stdout

    def wait_remote(self, command, label, timeout):
        def probe():
            try:
                result = subprocess.run(
                    self.ssh + ["sh -se"], input=command, capture_output=True, text=True, timeout=12
                )
            except subprocess.TimeoutExpired:
                return False
            return result.returncode == 0
        return wait_until(probe, label, timeout, self.stopped)

    def transfer(self, path, destination):
        with path.open("rb") as contents:
            run(self.ssh + ["cat >" + shlex.quote(destination)], stdin=contents, timeout=280)
        measured = self.remote("sha256sum " + shlex.quote(destination)).split()[0]
        if measured != digest(path):
            raise RuntimeError(f"Guest transfer checksum mismatch for {path.name}")

    def assert_http(self, url, needle, insecure=False):
        def probe():
            command = [
                "curl", "--noproxy", "*", "-isS", "--max-time", "4",
                "--write-out", "\n%{http_code}",
            ]
            if insecure:
                command += ["--insecure"]  # This guest generates its own self-signed key.
            response = subprocess.run(command + [url], capture_output=True, text=True)
            return response.returncode == 0 and luci_reply(response.stdout, needle)
        wait_until(probe, f"LuCI at {url}", 45, self.stopped)


def luci_reply(response, needle):
    page, _, status = response.rpartition("\n")
    headers, _, body = page.partition("\n\n")
    if needle.lower() not in body.lower():
        return False
    if status == "200":
        return True
    return status == "403" and "x-luci-login-required: yes" in headers.lower().splitlines()


RUNTIME_CHECKS = """
set -eu
test "$(uci -q get network.lan.ipaddr | cut -d/ -f1)" = 192.168.1.1
test "$(uci -q get network.wan.proto)" = dhcp
case "$(ifstatus wan | jsonfilter -e '@["ipv4-address"][0].address')" in 10.0.2.*) ;; *) exit 1;; esac
test "$(uci -q get dhcp.lan.interface)" = lan
fw4 -q check
for pkg in luci luci-app-store luci-app-openclash luci-app-zerotier ddns-scripts-aliyun dnsmasq-full smartdns adblock luci-app-filemanager vnstat2 ppp-mod-pppoe tailscale luci-app-tailscale-community luci-i18n-tailscale-community-zh-cn; do
    apk info -e "$pkg" >/dev/null
done
for service in tailscale adblock smartdns sqm pbr openclash zerotier ddns istore tasks ttyd miniupnpd; do
    if test -x "/etc/init.d/$service" && "/etc/init.d/$service" enabled; then
        echo "Unexpected startup service: $service"
        exit 1
    fi
done
for process in clash_meta zerotier-one dockerd ttyd tailscaled; do
    if pidof "$process" >/dev/null; then echo "Unexpected active process: $process"; exit 1; fi
done
test -z "$(uci -q get network.wan.username || true)"
test -z "$(uci -q get network.wan.password || true)"
test -x /etc/openclash/core/clash_meta
test -x /usr/sbin/upgrade-x86
test ! -e /etc/public-enhanced-services
test ! -e /etc/tailscale/tailscaled.state
ubus -v list tailscale | grep -q get_settings
ubus call tailscale get_settings | jq -se 'length == 1 and .[0] == {}' >/dev/null
if pidof tailscaled >/dev/null; then exit 1; fi
test "$(uci get luci.themes.Argon)" = /luci-static/argon
test "$(uci get luci.themes.Material)" = /luci-static/material
test "$(uci get luci.themes.OpenWrt2020)" = /luci-static/openwrt2020
test "$(uci get adblock.global.adb_enabled)" = 0
test "$(uci get adblock.global.adb_dns)" = dnsmasq
test "$(uci get adblock.global.adb_nftforce)" = 0
test "$(uci get upnpd.config.enabled)" = 0
test "$(uci get upnpd.config.secure_mode)" = 1
test "$(uci get smartdns.@smartdns[0].enabled)" = 0
test "$(uci get smartdns.@smartdns[0].port)" = 6053
test "$(uci get smartdns.@smartdns[0].auto_set_dnsmasq)" = 0
test "$(uci get smartdns.@smartdns[0].bind_device)" = 1
test "$(uci get smartdns.@smartdns[0].bind_device_name)" = lo
test "$(uci get dhcp.@dnsmasq[0].dns_redirect)" = 0
if nft list ruleset | grep -q 'DNSMASQ HIJACK'; then exit 1; fi
netstat -lnutp | awk '$4 ~ /:53$/ { seen++; if ($NF !~ /[/]dnsmasq$/) bad=1 } END { exit (bad || !seen) }'
sysupgrade -b /tmp/first-boot-backup.tar.gz
test "$(wc -c </tmp/first-boot-backup.tar.gz)" -le 16777216
rm -f /tmp/first-boot-backup.tar.gz
echo "LAN, WAN DHCP, LAN DNS, firewall, enhanced packages, service defaults and backup sizing passed"
"""


COMPONENT_CHECKS = """
set -eu
for app in adguardhome https-dns-proxy unbound dockerd mwan3 nlbwmon filebrowser openvpn; do
    if [ -e "/etc/init.d/$app" ] || grep -Fxq "$app" /usr/share/public-enhanced/optional-services; then
        echo "Retired service present: $app"
        exit 1
    fi
done
test ! -f /etc/sysctl.d/12-br-netfilter-ip.conf
test ! -f /etc/sysctl.d/50-adguardhome.conf
for flag in /proc/sys/net/bridge/bridge-nf-call-iptables /proc/sys/net/bridge/bridge-nf-call-ip6tables; do
    [ ! -e "$flag" ] || test "$(cat "$flag")" = 0
done
echo "Retired services absent and bridge filtering defaults passed"
"""


def check_root(guest, disk, efi=True, size=True):
    boot = "test -d" if efi else "test ! -d"
    command = f"""
set -eu
{boot} /sys/firmware/efi
test "$(awk '$5 == "/" {{ print $3; exit }}' /proc/self/mountinfo)" = "$(cat /sys/class/block/{disk}/dev)"
"""
    if size:
        command += f'test "$(cat /sys/class/block/{disk}/size)" = 8388608\n'
    guest.remote(command + f'echo "Boot mode and root device {disk} passed"\n')


def check_runtime(guest):
    guest.remote("""test "$(uci -q get network.wan.proto)" = dhcp""")
    guest.wait_remote(
        """test "$(ifstatus wan | jsonfilter -e '@.up')" = true""",
        "WAN DHCP lease",
        timeout=75,
    )
    guest.wait_remote(
        "pidof dnsmasq >/dev/null && nslookup downloads.immortalwrt.org 127.0.0.1 >/dev/null 2>&1",
        "DNS resolver listening and resolving after DHCP",
        timeout=75,
    )
    guest.wait_remote("ubus -v list tailscale | grep -q get_settings", "Tailscale LuCI RPC", 45)
    guest.remote(RUNTIME_CHECKS)
    guest.remote(COMPONENT_CHECKS)
    guest.remote(Path(__file__).with_name("check-bridge.sh").read_text())
    guest.remote(Path(__file__).with_name("check-mesh.sh").read_text())
    if guest.remote("uci -q get uhttpd.main.listen_https || true").strip():
        guest.assert_http(f"https://127.0.0.1:{guest.https_port}/cgi-bin/luci/", "luci", insecure=True)
    else:
        guest.assert_http(f"http://127.0.0.1:{guest.http_port}/cgi-bin/luci/", "luci")
    print("LuCI sign-in page passed on the configured LAN listener", flush=True)


@contextlib.contextmanager
def pppoe_peer(work):
    if os.environ.get("VM_TEST_PPPOE") != "1":
        print("PPPoE link test omitted. Set VM_TEST_PPPOE=1 on a Linux host with pppoe and sudo.")
        yield None
        return
    tag = uuid.uuid4().hex[:8]
    options = work / "pppoe-options"
    options.write_text("noauth\nnodefaultroute\nnoproxyarp\nmtu 1492\nmru 1492\n")
    script = Path(__file__).with_name("pppoe.sh")
    tap = f"wt{tag}"
    namespace = f"wn{tag}"
    arguments = [namespace, tap, f"wb{tag}", f"wv{tag}", f"wp{tag}", str(options)]
    with (work / "pppoe.log").open("wb") as log:
        proc = subprocess.Popen(["bash", str(script), "start", *arguments], stdout=log, stderr=log)
        try:
            def peer_ready():
                tasks = subprocess.run(
                    ["sudo", "-n", "ip", "netns", "exec", namespace, "pgrep", "-x", "pppoe-server"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                return tasks.returncode == 0

            wait_until(peer_ready, "isolated PPPoE peer", 20, lambda: proc.poll() is not None)
            yield tap
        finally:
            subprocess.run(["bash", str(script), "stop", *arguments], check=True)
            if proc.poll() is None:
                proc.terminate()
            proc.wait(timeout=10)


def check_pppoe(guest):
    guest.remote("""
set -eu
for dev in /sys/class/net/eth*; do
    if [ "$(cat "$dev/address")" = 52:54:00:40:01:03 ]; then
        pppdev="$(basename "$dev")"
        break
    fi
done
test -n "$pppdev"
uci -q batch <<EOF
set network.vmqa=interface
set network.vmqa.proto=pppoe
set network.vmqa.device=$pppdev
set network.vmqa.username=isolated-vm
set network.vmqa.password=isolated-vm-test
set network.vmqa.ipv6=0
set network.vmqa.defaultroute=0
EOF
uci commit network
/etc/init.d/network reload
ifup vmqa
""")
    guest.wait_remote(
        """test "$(ifstatus vmqa | jsonfilter -e '@.up')" = true""",
        "PPPoE session and IPCP negotiation", timeout=75,
    )
    guest.remote("""
set -eu
test "$(ifstatus vmqa | jsonfilter -e '@["ipv4-address"][0].address')" = 198.18.55.2
ping -I pppoe-vmqa -c 2 -W 4 198.18.55.1
ifdown vmqa
uci delete network.vmqa
uci commit network
echo "Isolated PPPoE link negotiated and forwarded packets"
""")


def check_istore(guest):
    guest.remote("""
set -eu
apk info -v | sort >/tmp/vm-store-inventory
for cfg in network dhcp firewall; do uci export "$cfg" >"/tmp/vm-store-$cfg"; done
/bin/is-opkg update
for meta in app-meta-aria2 app-meta-rtp2httpd; do
    if apk info -e "$meta" >/dev/null; then echo "Expected absent before test: $meta"; exit 1; fi
    /bin/is-opkg install "$meta"
    apk info -e "$meta" >/dev/null
    /bin/is-opkg remove "$meta"
    apk info -v | sort | cmp -s /tmp/vm-store-inventory -
    for cfg in network dhcp firewall; do uci export "$cfg" | cmp -s "/tmp/vm-store-$cfg" -; done
    echo "iStore $meta install/removal restored package and UCI inventory"
done
""", timeout=360)


def upgrade_dispatched(returncode, stdout, stderr):
    # procd execs the upgrade helper without replying to the pending ubus
    # call. Only the exact post-dispatch disconnect can reach reboot checks.
    transcript = stdout + stderr
    return returncode in (0, 255) or (
        "Commencing upgrade" in transcript and "Connection failed" in transcript
    )


def upgrade(guest, target, mismatch):
    guest.remote("""
set -eu
test -b /dev/nvme0n1p3
mkdir -p /srv
mkfs.ext4 -q /dev/nvme0n1p3
mount /dev/nvme0n1p3 /srv
printf '%s\\n' 'synthetic release QA data' >/srv/sentinel
sha256sum /srv/sentinel >/srv/sentinel.sha256
block info /dev/nvme0n1p3 >/srv/partition-before
sgdisk -i 2 /dev/nvme0n1 | awk '/^Partition unique GUID:/ {print $4}' >/srv/root-id-before
test -s /srv/root-id-before
cat /proc/sys/kernel/random/boot_id >/srv/boot-before
uci set system.@system[0].description='public firmware upgrade QA'
uci -q delete luci.themes.Material || true
uci set luci.main.mediaurlbase=/luci-static/bootstrap-light
uci set smartdns.@smartdns[0].port=6054
uci set dhcp.@dnsmasq[0].dns_redirect=1
uci commit
mkdir -p /etc/tailscale
echo public-upgrade-test >/etc/tailscale/tailscaled.state
/etc/init.d/ddns enable
/etc/init.d/vnstat enable
touch /usr/share/upgrade-root-rewrite-proof
sync
""")
    guest.transfer(mismatch, "/tmp/layout-mismatch.img.gz")
    guest.remote("""
set -eu
dd if=/dev/nvme0n1 bs=512 count=63 2>/dev/null | sha256sum >/tmp/table-before
if sysupgrade -T /tmp/layout-mismatch.img.gz >/tmp/layout-check.log 2>&1; then
    echo "Unexpected acceptance of a different root partition size"
    exit 1
fi
cat /tmp/layout-check.log
grep -Eiq 'layout|partition' /tmp/layout-check.log
dd if=/dev/nvme0n1 bs=512 count=63 2>/dev/null | sha256sum | cmp -s /tmp/table-before -
sha256sum -c /srv/sentinel.sha256
rm -f /tmp/layout-mismatch.img.gz
echo "Mismatched geometry refused before writing"
""")
    image = "/tmp/" + target.name
    guest.transfer(target, image)
    for name in ("SHA256SUMS", "upgrade-x86.sh", "firmware.manifest"):
        guest.transfer(target.parent / name, "/tmp/" + name)
    guest.remote("ln -s " + shlex.quote(image) + " /tmp/validated-upgrade.img.gz")
    guest.remote("image=" + shlex.quote(image) + """
if [ -x /etc/init.d/dockerd ]; then
    /etc/init.d/dockerd enable
    if sh /tmp/upgrade-x86.sh "$image" >/tmp/migration-test.log 2>&1; then
        echo "Accepted an enabled Docker service missing in the new image"
        exit 1
    fi
    grep -q dockerd /tmp/migration-test.log
    /etc/init.d/dockerd enabled
    /etc/init.d/dockerd disable
    sha256sum -c /srv/sentinel.sha256
    echo "Stopped migration before removing an enabled service"
fi
""")
    guest.remote("""
set -eu
sysupgrade -T /tmp/validated-upgrade.img.gz
if sysupgrade -T -p /tmp/validated-upgrade.img.gz >/tmp/erase-layout.log 2>&1; then
    echo "Unexpected acceptance of an upgrade with preservation disabled"
    exit 1
fi
grep -Eiq 'preserv|partition' /tmp/erase-layout.log
""")
    previous_boot = guest.remote("cat /proc/sys/kernel/random/boot_id\n").strip()
    rerun = subprocess.run(
        guest.ssh + ["sh /tmp/upgrade-x86.sh --apply " + shlex.quote(image)],
        capture_output=True, text=True, timeout=550,
    )
    (guest.directory / "sysupgrade.log").write_text(rerun.stdout + rerun.stderr)
    if not upgrade_dispatched(rerun.returncode, rerun.stdout, rerun.stderr):
        raise RuntimeError("sysupgrade did not start")
    guest.wait_remote(
        f"test \"$(cat /proc/sys/kernel/random/boot_id)\" != {shlex.quote(previous_boot)}",
        "reboot following in-place sysupgrade", timeout=UPGRADE_REBOOT_TIMEOUT,
    )
    check_root(guest, "nvme0n1p2")
    guest.wait_remote("test ! -e /etc/public-enhanced-services && /etc/init.d/ddns enabled && "
                      "/etc/init.d/vnstat enabled && pidof vnstatd >/dev/null",
                      "restored optional service selection", timeout=60)
    guest.remote(COMPONENT_CHECKS)
    guest.remote("""
set -eu
test ! -e /usr/share/upgrade-root-rewrite-proof
test "$(uci get system.@system[0].description)" = 'public firmware upgrade QA'
test "$(uci get luci.themes.Material)" = /luci-static/material
test "$(uci get luci.main.mediaurlbase)" = /luci-static/bootstrap-light
test "$(uci get smartdns.@smartdns[0].port)" = 6054
test "$(uci get dhcp.@dnsmasq[0].dns_redirect)" = 1
test "$(cat /etc/tailscale/tailscaled.state)" = public-upgrade-test
if /etc/init.d/tailscale enabled; then exit 1; fi
test -x /usr/sbin/upgrade-x86
mkdir -p /srv
mount /dev/nvme0n1p3 /srv
sha256sum -c /srv/sentinel.sha256
block info /dev/nvme0n1p3 | cmp -s /srv/partition-before -
sgdisk -i 2 /dev/nvme0n1 | awk '/^Partition unique GUID:/ {print $4}' | cmp -s /srv/root-id-before -
echo "Upgrade preserved config, theme, service choices, Tailscale directory and the third partition"
""")


def check_backup_guard(guest, image):
    guest.transfer(image, "/tmp/backup-check.img.gz")
    guest.remote("""
set -eu
sysupgrade -T /tmp/backup-check.img.gz
echo bad | gzip >/tmp/not-an-archive.gz
if sysupgrade -T -f /tmp/not-an-archive.gz /tmp/backup-check.img.gz >/tmp/rejected.log 2>&1; then
    echo "Corrupt configuration archive passed preflight"
    exit 1
fi
cat /tmp/rejected.log
grep -q 'not a valid tar.gz' /tmp/rejected.log
rm -f /tmp/not-an-archive.gz
""")
    # The previous-release upgrade exercises the old writer. Exercise this
    # candidate's ramfs, archive validation and write path on its own disk too.
    previous_boot = guest.remote("cat /proc/sys/kernel/random/boot_id").strip()
    guest.remote("uci set system.@system[0].description='candidate restore' && uci commit system")
    result = subprocess.run(
        guest.ssh + ["sysupgrade /tmp/backup-check.img.gz"],
        capture_output=True, text=True, timeout=240,
    )
    (guest.directory / "self-upgrade.log").write_text(result.stdout + result.stderr)
    if not upgrade_dispatched(result.returncode, result.stdout, result.stderr):
        raise RuntimeError("candidate did not enter sysupgrade")
    guest.wait_remote(
        f"test \"$(cat /proc/sys/kernel/random/boot_id)\" != {shlex.quote(previous_boot)}",
        "candidate writer reboot", timeout=UPGRADE_REBOOT_TIMEOUT,
    )
    check_root(guest, "nvme0n1p2")
    guest.remote("test \"$(uci get system.@system[0].description)\" = 'candidate restore'")
    print("Candidate write path and backup restore passed", flush=True)


def log_excerpt(path):
    with path.open("rb") as log:
        head = 4096
        tail = 7000
        size = path.stat().st_size
        if size <= head + tail:
            excerpt = log.read()
        else:
            excerpt = log.read(head)
            log.seek(-tail, os.SEEK_END)
            excerpt += b"\n[... middle of log omitted ...]\n" + log.read(tail)
    decoded = ANSI_CONTROL.sub(b"", excerpt).decode(errors="replace")
    return "".join(char for char in decoded if char in "\n\t" or char.isprintable())


def copy_logs(source, destination):
    destination.mkdir(parents=True, exist_ok=True)
    for path in sorted([*source.glob("*/*.log"), *source.glob("*.log")]):
        target = destination if path.parent == source else destination / path.parent.name
        target.mkdir(exist_ok=True)
        shutil.copyfile(path, target / path.name)


def harness(arguments, work):
    key = work / "vm-key"
    run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "isolated-vm", "-f", str(key)])
    baseline_image = baseline(work)
    primary = work / "efi.raw"
    secondary = work / "second-efi.raw"
    extract(arguments.efi, primary)
    extract(arguments.previous or arguments.efi, secondary)
    if partition_field(primary, 2, "Partition unique GUID") == partition_field(
        secondary, 2, "Partition unique GUID"
    ):
        distinguish_efi_copy(secondary, work)

    with pppoe_peer(work) as tap, Guest(
        work / "efi", primary, key, uefi=True, secondary=secondary, tap=tap
    ) as guest:
        check_root(guest, "nvme0n1p2")
        check_runtime(guest)
        if tap:
            check_pppoe(guest)
        check_istore(guest)
        check_backup_guard(guest, arguments.efi)

    with Guest(work / "efi-usb", primary, key, uefi=True, secondary=secondary, boot_other=True) as guest:
        check_root(guest, "sda2")

    add_data_partition(secondary)
    with Guest(work / "efi-upgrade", secondary, key, uefi=True, secondary=primary) as guest:
        check_root(guest, "nvme0n1p2")
        upgrade(guest, arguments.efi, baseline_image)

    primary.unlink()
    secondary.unlink()

    bios = work / "bios.raw"
    extract(arguments.bios, bios)
    with Guest(work / "bios", bios, key) as guest:
        check_root(guest, "sda2", efi=False)
        check_runtime(guest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("efi", type=Path)
    parser.add_argument("bios", type=Path)
    parser.add_argument("previous", type=Path, nargs="?")
    arguments = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="immortalwrt-x86-vm-") as temporary:
        work = Path(temporary)
        try:
            harness(arguments, work)
        except Exception:
            for log in sorted([*work.glob("*/*.log"), *work.glob("*.log")]):
                print(f"--- {log.parent.name}/{log.name} ---", file=sys.stderr)
                print(log_excerpt(log), file=sys.stderr)
            raise
        finally:
            if log_dir := os.environ.get("VM_LOG_DIR"):
                copy_logs(work, Path(log_dir))


if __name__ == "__main__":
    main()
