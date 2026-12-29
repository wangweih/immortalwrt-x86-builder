"""Stage the reviewed LuCI OpenClash payload for the public APK."""
from pathlib import Path
import shutil
import sys

VERSION = "0.48.002-r1002"
OMIT = {
    "usr/share/openclash/ui",
    "etc/openclash/Country.mmdb",
    "etc/openclash/GeoSite.dat",
    "etc/openclash/rule_provider/oc-cn-domain.mrs",
    "www/luci-static/resources/openclash/fonts/TwemojiMozilla-flags.woff2",
    "www/luci-static/resources/openclash/img/oixcloud.png",
}


def prepare(source, target):
    root = source / "root"
    if "PKG_VERSION:=0.48.002\n" not in (source / "Makefile").read_text():
        raise ValueError("unexpected LuCI OpenClash source version")

    def excluded(path, names):
        directory = Path(path).relative_to(root)
        return {name for name in names if (directory / name).as_posix() in OMIT}

    shutil.copytree(root, target, dirs_exist_ok=True, symlinks=True, ignore=excluded)
    luci = target / "usr/lib/lua/luci"
    shutil.copytree(source / "luasrc", luci, dirs_exist_ok=True, symlinks=True)
    for file in [luci / "openclash.lua", *(luci / "view/openclash").glob("*.htm")]:
        file.write_text(file.read_text().replace("@OPENCLASH_VERSION@", VERSION))

    init = target / "etc/init.d/openclash"
    # Reapply the optional marked-UDP exception when OpenClash recreates
    # its chains. Keep the administrator's custom firewall file independent.
    script = init.read_text()
    hook = 'if [ -f "/etc/openclash/custom/openclash_custom_firewall_rules.sh" ]; then'
    if script.count(hook) != 1:
        raise ValueError("unrecognized OpenClash firewall hook")
    script = script.replace(hook, '[ ! -x /usr/sbin/mesh-tune ] || /usr/sbin/mesh-tune openclash\n' + hook)
    init.write_text(script)
    init.chmod(0o755)
    for file in (target / "usr/share/openclash").rglob("*"):
        if file.is_file() or file.is_dir():
            file.chmod(0o755)


if __name__ == "__main__":
    prepare(Path(sys.argv[1]), Path(sys.argv[2]))
