"""Apply this distribution's iStore APK changes to the pinned upstream script."""
import sys


def replace(source, old, new):
    if source.count(old) != 1:
        raise ValueError("unexpected upstream iStore layout: " + old.splitlines()[0])
    return source.replace(old, new, 1)


def patch(source):
    start = source.index("        rm -rf ${IS_ROOT}/var/tmp")
    end = source.index("    else\n", start)
    source = source[:start] + '''        {
            echo "cache-dir $LISTS_DIR"
            echo "repository $FEEDS_SERVER/$ARCH/nas/packages.adb"
            echo "repository $FEEDS_SERVER/all/nas_luci/packages.adb"
            echo "repository $FEEDS_SERVER/all/store/packages.adb"
            echo "repository $FEEDS_SERVER/all/meta/packages.adb"
        } > "$APK_CONF"
''' + source[end:]
    source = replace(
        source,
        '''apk_wrap() {
    APK_CONFIG=${APK_CONF} apk "$@"
}''',
        '''apk_wrap() (
    local key_dir key
    key_dir=$(mktemp -d) || exit 1
    trap 'rm -rf "$key_dir"' EXIT
    for key in /etc/apk/keys/*; do
        [ -f "$key" ] || continue
        ln -s "$key" "$key_dir/${key##*/}" || exit 1
    done
    ln -s /usr/share/istore/keys/istore.pem "$key_dir/istore-feed.pem" || exit 1
    APK_CONFIG="$APK_CONF" apk --keys-dir "$key_dir" "$@"
)''',
    )
    source = replace(
        source,
        '''    if $USE_APK; then
        apk_wrap update
    else
        opkg -f ${IS_ROOT}/etc/opkg_o.conf --offline-root ${IS_ROOT} update
    fi
    return 0''',
        '''    if $USE_APK; then
        apk_wrap update
    else
        opkg -f ${IS_ROOT}/etc/opkg_o.conf --offline-root ${IS_ROOT} update
    fi''',
    )
    source = replace(
        source, "check_self_upgrade() {\n",
        "check_self_upgrade() {\n    $USE_APK && return 0\n",
    )
    source = replace(
        source, "do_self_upgrade() {\n",
        '''do_self_upgrade() {
    if $USE_APK; then
        echo "Update iStore with a firmware release." >&2
        return 1
    fi
''',
    )
    source = replace(
        source, "try_upgrade_depends() {\n",
        '''try_upgrade_depends() {
    # APK resolves dependencies through the app meta-package. Adding them
    # separately would persist them as explicit selections in /etc/apk/world.
    $USE_APK && return 0
''',
    )
    return replace(source, 'CMD_INSTALL="apk add --allow-untrusted"', 'CMD_INSTALL="apk add"')


def patch_controller(source):
    old = '"/tmp/run/istore-meta/meta"'
    if source.count(old) != 2:
        raise ValueError("unexpected upstream iStore metadata paths")
    # Read APK metadata directly after reboot, with the init service disabled.
    return source.replace(old, '"/lib/apk/meta"')


def patch_init(source):
    start = source.index("    local iface HASH")
    end = source.index('    echo "{', start)
    return source[:start] + """    local HASH
    HASH=$(tr -d '-' < /proc/sys/kernel/random/uuid)
    [ "${#HASH}" -eq 32 ] || return 1

""" + source[end:]


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) == 2 else "is-opkg"
    patcher = {"is-opkg": patch, "controller": patch_controller, "init": patch_init}[mode]
    sys.stdout.write(patcher(sys.stdin.read()))
