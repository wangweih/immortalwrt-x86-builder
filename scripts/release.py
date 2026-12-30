#!/usr/bin/env python3
"""Verify upstream inputs and audit the selected package set."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit


def stable_versions(index, series):
    if not re.fullmatch(r'[0-9]{2}\.[0-9]{2}', series):
        raise ValueError('invalid release series')
    versions = re.findall(r'href="' + re.escape(series) + r'\.(\d+)/"', index)
    if not versions:
        raise ValueError(f"no stable release found for {series}")
    return [f"{series}.{v}" for v in sorted(set(map(int, versions)), reverse=True)]


def latest_stable(index, series):
    return stable_versions(index, series)[0]


def http_status(url):
    result = subprocess.run([
        'curl', '--proto', '=https', '--proto-redir', '=https', '--location', '--silent',
        '--show-error', '--retry', '3', '--connect-timeout', '15', '--max-time', '45',
        '--output', os.devnull, '--write-out', '%{http_code}', url,
    ], check=True, stdout=subprocess.PIPE, text=True)
    return int(result.stdout)


def latest_x86(index, series, probe=http_status):
    # Release directories can appear before all targets have been published.
    for version in stable_versions(index, series):
        target = f'https://downloads.immortalwrt.org/releases/{version}/targets/x86/64/'
        status = probe(target + 'sha256sums')
        if status == 200:
            return version
        if status != 404:
            raise ValueError(f'{target}sha256sums returned HTTP {status}')
        directory = probe(target)
        if directory != 404:
            raise ValueError(f'{target} returned HTTP {directory} but sha256sums is missing')
        print(f'Skipping {version}: x86/64 target not published yet', file=sys.stderr)
    raise ValueError(f'no published x86/64 target found for {series}')


def check_version(version, tags):
    candidate = tuple(map(int, version.split('.')))
    for tag in tags:
        match = re.fullmatch(r'enhanced-(\d+\.\d+\.\d+)-[0-9a-f]{12}', tag.strip())
        if match and tuple(map(int, match[1].split('.'))) > candidate:
            raise ValueError(f'refusing to downgrade from {match[1]} to {version}')


def build_id(lock):
    return hashlib.sha256(json.dumps(lock, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def checksum(path):
    digest = hashlib.sha256()
    with Path(path).open('rb') as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def verify_signature(key_path, signature_path, data_path):
    key = base64.b64decode(Path(key_path).read_bytes().splitlines()[1], validate=True)
    signature = base64.b64decode(Path(signature_path).read_bytes().splitlines()[1], validate=True)
    if len(key) != 42 or len(signature) != 74 or key[:10] != signature[:10] or key[:2] != b'Ed':
        raise ValueError("upstream signature does not match the trusted usign key")
    with tempfile.TemporaryDirectory() as work:
        key_der = Path(work) / 'public.der'
        raw_sig = Path(work) / 'signature'
        key_der.write_bytes(bytes.fromhex('302a300506032b6570032100') + key[10:])
        raw_sig.write_bytes(signature[10:])
        subprocess.run([
            'openssl', 'pkeyutl', '-verify', '-pubin', '-keyform', 'DER',
            '-inkey', str(key_der), '-rawin', '-in', data_path, '-sigfile', str(raw_sig),
        ], check=True)


def verify_files(checksums, paths):
    entries = {}
    for line in Path(checksums).read_text().splitlines():
        match = re.fullmatch(r'([0-9a-f]{64}) [ *](\S+)', line)
        if match:
            digest, name = match.groups()
            if name in entries:
                raise ValueError(f"duplicate checksum for {name}")
            entries[name] = digest
    for path in map(Path, paths):
        if entries.get(path.name) != checksum(path):
            raise ValueError(f"unexpected or mismatched upstream file {path.name}")


# The 25.12 ImageBuilder's FormatPackages mutates pkg_ver inside foreach.
# Reset it per iteration, otherwise versionless packages inherit a previous pin.
def prepare_package_pins(path):
    makefile = Path(path)
    body = makefile.read_text()
    line = '  $(if $(findstring =,$(pkg)),$(eval pkg_ver:==$(lastword $(subst =, ,$(pkg)))))'
    fixed = '  $(eval pkg_ver:=$(if $(findstring =,$(pkg)),=$(lastword $(subst =, ,$(pkg)))))'
    if body.count(fixed) == 1:
        return
    if body.count(line) != 1:
        raise ValueError('unsupported ImageBuilder package version formatter')
    makefile.write_text(body.replace(line, fixed, 1))


def repositories(path, version):
    required = {'targets/x86/64/packages/packages.adb'}
    required.update(f'packages/x86_64/{feed}/packages.adb'
                    for feed in ('base', 'luci', 'packages', 'routing', 'telephony'))
    approved = set()
    kmods = re.compile(r'targets/x86/64/kmods/[0-9a-f.-]+/packages\.adb')
    prefix = f'/releases/{version}/'
    for line in Path(path).read_text().splitlines():
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        url = urlsplit(line.replace('https://mirrors.vsean.net/openwrt/', 'https://downloads.immortalwrt.org/'))
        if url.scheme != 'https' or url.netloc != 'downloads.immortalwrt.org' or not url.path.startswith(prefix):
            raise ValueError('non-ImmortalWrt or wrong-release APK repository')
        suffix = url.path[len(prefix):]
        if url.query or url.fragment or (suffix not in required and not kmods.fullmatch(suffix)):
            raise ValueError('unexpected APK repository path')
        approved.add(suffix)
    if not required.issubset(approved) or sum(bool(kmods.fullmatch(p)) for p in approved) != 1:
        raise ValueError('official APK repository set incomplete')
    Path(path).write_text(''.join(f'https://downloads.immortalwrt.org{prefix}{item}\n' for item in sorted(approved)))


# The first release accepts open-source licenses only. Firmware with separate binary
# terms is excluded even when its driver package advertises a GPL license.
LICENSE = re.compile(
    r'(?:A?GPL-[123](?:\.\d)?(?:-(?:only|or-later)|\+)?|LGPL-[23](?:\.\d)?(?:-(?:only|or-later)|\+)?'
    r'|Apache-2\.0|MIT(?:-0)?|BSD(?:-[234]-Clause)?|MPL-2\.0|ISC|Zlib|Unlicense|CC0-1\.0'
    r'|CC-BY(?:-SA)?-[34]\.0|OpenSSL|SSLeay|BSL-1\.0|0BSD|WTFPL|Python-2\.0|PSF-2\.0'
    r'|Artistic-[12]\.0|EPL-[12]\.0|CDDL-1\.[01]|OFL-1\.[01]|bzip2-1\.0\.6|libpng-2\.0'
    r'|X11|Curl|curl|Unicode-DFS-2016|Unicode-3\.0|BSD-Source-Code|LicenseRef-(?:Public-Domain|BSD)'
    r'|GPLv[23]\+?|GPL-3\.0-with-GCC-exception|GCC-exception-3\.1|bzip2-1\.0\.8|AFL-2\.1'
    r'|ICU|GD|BSD-3c|IJG|Public-Domain|GFDL-1\.2|Libpng|BSD-4-Clause-UC|ZPL-2\.1|TCP-wrappers)',
    re.IGNORECASE,
)
DENY_PACKAGE = re.compile(r'(?:^|[-_])(?:firmware|microcode|nonfree)(?:$|[-_])', re.I)
CUSTOM = {'luci-app-store', 'luci-lib-taskd', 'luci-lib-xterm', 'taskd', 'luci-app-openclash'}


def installed_package_ids(database):
    result = {}
    for stanza in Path(database).read_text().split('\n\n'):
        if not stanza.strip():
            continue
        info = {}
        for line in stanza.splitlines():
            if line[:2] in {'P:', 'V:', 'C:'}:
                info[line[0]] = line[2:]
        if {'P', 'V', 'C'} <= info.keys():
            result[info['P'], info['V']] = info['C']
    return result


def reviewed_source(item, review):
    # Before ImmortalWrt 1155ab7, APK origins repeated the same feed prefix.
    # Compare the two spellings without rewriting the signed package ledger.
    if 'origin' in review:
        origin = re.sub(r'^feeds/(packages|luci)/feeds/\1/', r'feeds/\1/', item.get('origin', ''))
        if origin != review['origin']:
            return ''
    if item['version'] == review.get('version'):
        return review.get('source', '')
    return review.get('sources', {}).get(item['version'], '')


def audit_packages(source, policy, database):
    approved = json.loads(Path(policy).read_text())
    installed = installed_package_ids(database)
    # ImageBuilder exclusions affect the requested set. Dependencies may
    # still pull a package back in, so audit the resolved closure as well.
    profile = Path(__file__).resolve().parents[1] / 'config/enhanced-packages.txt'
    excluded = {p[1:] for p in profile.read_text().splitlines() if p.startswith('-')}
    result = []
    violations = []
    for item in json.loads(Path(source).read_text()):
        name = item['name']
        license_id = item.get('license', '')
        if name in excluded:
            violations.append(f'excluded package reintroduced: {name}')
        if DENY_PACKAGE.search(name):
            violations.append(f'{name} includes firmware or microcode')
        atoms = re.sub(r'\b(?:AND|OR|WITH)\b|[(),/;]', ' ', license_id).split()
        exception = approved.get(name, {})
        source_url = reviewed_source(item, exception)
        if (source_url.startswith('https://')
                and license_id in exception.get('labels', [])
                and LICENSE.fullmatch(exception.get('license', ''))):
            item['reviewed-license'] = exception['license']
            item['reviewed-source'] = source_url
        elif not atoms or not all(LICENSE.fullmatch(atom) for atom in atoms):
            violations.append(f"{name} {item['version']} has unreviewed license metadata "
                              f"({license_id!r}, origin={item.get('origin')!r})")
        if name not in CUSTOM:
            package_id = installed.get((name, item['version']))
            if package_id is None:
                violations.append(f'{name} package identity missing from APK database')
            else:
                item['apk-package-id'] = package_id
        result.append(item)
    if violations:
        raise ValueError('package audit:\n' + '\n'.join(sorted(violations)))
    return sorted(result, key=lambda item: item['name'])


SENSITIVE = [
    re.compile(rb'(?i)\btskey-(?:auth|api|client|oauth|webhook)-[A-Za-z0-9_-]+'),
    re.compile(rb'(?im)^\s*option\s+(?:auth_?key|loginserver_authkey|custom_login_authkey)\s+["\x27]?[^\s"\x27]'),
    re.compile(rb'-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----'),
    re.compile(rb'\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}|AKIA[A-Z0-9]{16})\b'),
    re.compile(rb'(?im)^\s*(?:option\s+)?(?:password|passwd|secret|private_key|api_token|username)\s+[:=]?\s*["\x27][^"\x27\r\n]+["\x27]'),
    re.compile(rb'(?im)^\s*(?:option\s+)?(?:ipaddr|lan_ipaddr|dns_server)\s+["\x27]?(?:10\.|172\.(?:1[6-9]|2\d|3[01])\.)\d+\.\d+'),
    re.compile(rb'(?i)(?:https?://[^/\s@:]+:[^/\s@]+@|https?://[^\s"<>]+\?(?:[^#\s]*&)?(?:token|access_token|authkey)=[a-z0-9_-]{12,})'),
    re.compile(rb'/Users/[^/\s]+/(?:Documents|Library|Desktop)/'),
]


def sensitive(data):
    return next((pattern for pattern in SENSITIVE if pattern.search(data)), None)


PUBLIC_FILE_REFERENCES = {
    'etc/config/luci': {b'option passwd "/etc/passwd"'},
    'etc/config/openvpn_recipes': {b"option secret 'shared-secret.key'"},
    'etc/config/rpcd': {b"option username 'root'", b"option password '$p$root'"},
}


def audit_image(root):
    root = Path(root)
    problems = []
    for pat in (
        'etc/dropbear/dropbear_*_host_key', 'etc/ssh/ssh_host_*_key', 'root/.ssh/*',
        'etc/authorized_keys', 'etc/openclash/config/*.yaml', 'etc/openclash/config/*.yml',
        'etc/openclash/backup/*', 'etc/openclash/history/*', 'var/lib/zerotier-one/identity.*',
        'etc/zerotier/*/identity.*', 'etc/zerotier/identity.*', 'etc/.app_store.id',
        'etc/tailscale/**/*', 'var/lib/tailscale/**/*', 'etc/public-enhanced-services',
        'lib/upgrade/keep.d/public-enhanced-services', 'etc/init.d/hs-pair',
        'etc/rc.d/*hs-pair', 'etc/hotplug.d/iface/97-hs-udp-gro',
        'etc/hotplug.d/iface/98-zt-wan-guard', 'etc/zt-wan-guard/**/*',
        'etc/nftables.d/71-hs-disco.nft',
        'usr/share/openclash/ui/**/*', 'etc/openclash/*.mmdb', 'etc/openclash/*.dat',
        'etc/openclash/*.mrs', 'lib/firmware/**/*', 'srv/**/*',
    ):
        for entry in root.glob(pat):
            if entry.is_symlink() or entry.is_file():
                problems.append(f'unexpected image file {entry.relative_to(root)}')
    for parent in ('etc/config', 'etc/uci-defaults', 'etc/apk'):
        for entry in (root / parent).rglob('*'):
            if entry.is_file() and not entry.is_symlink():
                relative = entry.relative_to(root).as_posix()
                accepted = PUBLIC_FILE_REFERENCES.get(relative)
                content = entry.read_bytes()
                if accepted:
                    content = b'\n'.join(
                        line for line in content.splitlines() if b' '.join(line.split()) not in accepted
                    )
                if sensitive(content):
                    problems.append(f'possible private value in {relative}')
    shadow_path = root / 'etc/shadow'
    if shadow_path.is_file():
        root_record = next((line for line in shadow_path.read_text().splitlines() if line.startswith('root:')), 'root:missing')
        if root_record.split(':')[1] not in ('', '!', '*', '!!'):
            problems.append('root password is preset or root account is missing')
    else:
        problems.append('shadow file is missing')
    if problems:
        raise ValueError('\n'.join(sorted(set(problems))))


def audit_git():
    paths = subprocess.check_output(['git', 'ls-files', '-z']).split(b'\0')
    for raw in filter(None, paths):
        path = Path(os.fsdecode(raw))
        if path.is_symlink() or path.suffix.lower() in {'.apk', '.img', '.gz', '.raw', '.pem', '.key', '.log', '.zip'}:
            raise ValueError(f'unexpected repository file {path}')
        if path.parts[0] != 'tests' and path.name not in {'release.py', 'test_patch.py', 'LICENSE'}:
            if sensitive(path.read_bytes()):
                raise ValueError(f'possible private value in {path}')
    identities = subprocess.check_output(['git', 'log', '--all', '--format=%ae%n%ce'], text=True)
    if any(not identity.endswith('@users.noreply.github.com') for identity in identities.split()):
        raise ValueError('Git history contains a non-noreply email address')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('operation', choices=[
        'latest', 'latest-x86', 'check-version', 'signature', 'checksums', 'repos', 'pkg-pins',
        'package-audit', 'image-audit', 'git-audit', 'id',
    ])
    parser.add_argument('values', nargs='*')
    args = parser.parse_args()
    values = args.values
    operations = {
        'latest': lambda: print(latest_stable(Path(values[0]).read_text(), values[1])),
        'latest-x86': lambda: print(latest_x86(Path(values[0]).read_text(), values[1])),
        'check-version': lambda: check_version(values[0], sys.stdin),
        'signature': lambda: verify_signature(*values),
        'checksums': lambda: verify_files(values[0], values[1:]),
        'repos': lambda: repositories(*values),
        'pkg-pins': lambda: prepare_package_pins(*values),
        'package-audit': lambda: print(json.dumps(audit_packages(*values), indent=2, sort_keys=True)),
        'image-audit': lambda: audit_image(*values),
        'git-audit': audit_git,
        'id': lambda: print(build_id(json.loads(Path(values[0]).read_text()))),
    }
    try:
        operations[args.operation]()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)


if __name__ == '__main__':
    main()
