#!/usr/bin/env python3
"""Seeds a second WebView into the product image: GrapheneOS' own Vanadium WebView under the package name of
the WebView of the stock OS.

- The APK is the one from the image, with only its package name and label changed (manifest, resource table). Code,
  native library and assets are byte for byte GrapheneOS'. Signed with the given key, because a changed APK
  cannot keep GrapheneOS' signature.
- An overlay for the framework adds it to the WebView implementations that can be chosen in the developer
  options. Vanadium stays the default and the fallback, nothing changes until the other one is chosen.

Requires avbroot and afsr in PATH. Strict: fails if the APK or the image do not look as expected.
"""
import argparse
import hashlib
import json
import re
import shutil
import struct
import subprocess
import tomllib
import zipfile
from pathlib import Path

OLD_PACKAGE = 'app.vanadium.webview'
NEW_PACKAGE = 'com.google.android.webview'
# The name the WebView has for the user, e.g. in the developer options. Apps can read it too.
OLD_LABEL = 'Vanadium System WebView'
NEW_LABEL = 'Android System WebView'
SEED_DIR = 'app/WebViewGoogle'
SEED_APK = f'{SEED_DIR}/WebViewGoogle.apk'
OVERLAY_APK = 'overlay/WebViewSeedOverlay.apk'
OVERLAY_PACKAGE = 'android.overlay.webviewseed'

OVERLAY_MANIFEST = f'''<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="{OVERLAY_PACKAGE}"
    android:versionCode="1" android:versionName="1.0">
    <application android:hasCode="false" />
    <overlay android:targetPackage="android" android:isStatic="true" android:priority="200" />
</manifest>
'''
# The first one that is available by default is the default. The seed is not: it has to be chosen, and it does
# not take part in the minimum version the framework derives from the default ones.
OVERLAY_CONFIG = f'''<?xml version="1.0" encoding="utf-8"?>
<webviewproviders>
    <webviewprovider description="Vanadium" packageName="{OLD_PACKAGE}" availableByDefault="true" />
    <webviewprovider description="Android System WebView" packageName="{NEW_PACKAGE}" />
</webviewproviders>
'''


def run(*args, cwd=None, stdout=None):
    return subprocess.run([str(a) for a in args], cwd=cwd, check=True, stdout=stdout)


def rename(value: str) -> str:
    if value == OLD_LABEL:
        return NEW_LABEL
    # The package itself and names derived from it (authorities, task affinity), not e.g. app.vanadium.config
    if value == OLD_PACKAGE or value.startswith(OLD_PACKAGE + '.'):
        return NEW_PACKAGE + value[len(OLD_PACKAGE):]
    return value


def rewrite_string_pool(pool: bytes, replace) -> tuple[bytes, list[str]]:
    """Rewrites a string pool chunk. Everything else refers to its strings by index."""
    pool_type, pool_header, pool_size, count, styles, flags, strings_start, styles_start = struct.unpack_from('<HHIIIIII', pool, 0)
    if pool_type != 1 or pool_size != len(pool):
        raise ValueError('Unexpected string pool')
    utf8 = bool(flags & 0x100)
    offsets = struct.unpack_from(f'<{count}I', pool, pool_header)
    style_offsets = pool[pool_header + 4 * count:pool_header + 4 * (count + styles)]
    style_data = pool[styles_start:] if styles else b''

    def length(pos: int, unit: int) -> tuple[int, int]:
        high = 0x80 if unit == 1 else 0x8000
        first = int.from_bytes(pool[pos:pos + unit], 'little')
        if first & high:
            return ((first & (high - 1)) << (8 * unit)) | int.from_bytes(pool[pos + unit:pos + 2 * unit], 'little'), pos + 2 * unit
        return first, pos + unit

    def encode_length(value: int, unit: int) -> bytes:
        high = 0x80 if unit == 1 else 0x8000
        if value >= high:
            return ((value >> (8 * unit)) | high).to_bytes(unit, 'little') + (value & ((1 << 8 * unit) - 1)).to_bytes(unit, 'little')
        return value.to_bytes(unit, 'little')

    raw_strings = []
    for offset in offsets:
        start = pos = strings_start + offset
        if utf8:
            _, pos = length(pos, 1)
            size, pos = length(pos, 1)
            raw_strings.append((pool[start:pos + size + 1], pool[pos:pos + size].decode('utf-8', 'replace')))
        else:
            size, pos = length(pos, 2)
            raw_strings.append((pool[start:pos + 2 * size + 2], pool[pos:pos + 2 * size].decode('utf-16-le', 'replace')))

    changed, blob, new_offsets = [], b'', []
    for raw, value in raw_strings:
        new_offsets.append(len(blob))
        new_value = replace(value)
        if new_value == value:
            blob += raw  # Untouched strings keep their exact encoding
            continue
        changed.append(value)
        if utf8:
            encoded = new_value.encode('utf-8')
            blob += encode_length(len(new_value), 1) + encode_length(len(encoded), 1) + encoded + b'\0'
        else:
            blob += encode_length(len(new_value), 2) + new_value.encode('utf-16-le') + b'\0\0'
    blob += b'\0' * (-len(blob) % 4)
    new_start = pool_header + 4 * (count + styles)
    header = struct.pack('<HHIIIIII', pool_type, pool_header, new_start + len(blob) + len(style_data), count, styles,
                         flags, new_start, new_start + len(blob) if styles else 0)
    return (header + pool[28:pool_header] + struct.pack(f'<{count}I', *new_offsets) + style_offsets + blob + style_data,
            changed)


def rename_in_manifest(data: bytes) -> tuple[bytes, list[str]]:
    file_type, file_header, file_size = struct.unpack_from('<HHI', data, 0)
    pool_size = struct.unpack_from('<I', data, 12)[0]
    if (file_type, file_header, file_size) != (3, 8, len(data)):
        raise ValueError('Unexpected binary XML')
    pool, changed = rewrite_string_pool(data[8:8 + pool_size], rename)
    result = pool + data[8 + pool_size:]
    return struct.pack('<HHI', file_type, file_header, 8 + len(result)) + result, changed


def rename_in_resources(data: bytes) -> bytes:
    """The resource table names its package in a field of fixed size."""
    table_type, table_header, table_size, packages = struct.unpack_from('<HHII', data, 0)
    if (table_type, table_size, packages) != (2, len(data), 1):
        raise ValueError('Unexpected resource table')
    pos = table_header
    while pos < len(data):
        chunk_type, _, chunk_size = struct.unpack_from('<HHI', data, pos)
        if chunk_type == 0x0200:
            name = data[pos + 12:pos + 12 + 256].decode('utf-16-le').rstrip('\0')
            if name != OLD_PACKAGE:
                raise ValueError(f'Resource table is for package {name}')
            new_name = NEW_PACKAGE.encode('utf-16-le').ljust(256, b'\0')
            return data[:pos + 12] + new_name + data[pos + 12 + 256:]
        pos += chunk_size
    raise ValueError('No package in resource table')


def create_seed_apk(source: Path, output: Path, work: Path, tools: dict, key: Path, cert: Path) -> dict:
    unaligned = work / 'seed-unaligned.apk'
    with zipfile.ZipFile(source) as original, zipfile.ZipFile(unaligned, 'w') as renamed:
        names = original.namelist()
        if any(n.startswith('lib/') and '+' in n for n in names) or 'classes2.dex' in names:
            raise ValueError('Unexpected content of the WebView APK')
        for info in original.infolist():
            if re.fullmatch(r'META-INF/[^/]+\.(SF|RSA|EC|DSA|MF)', info.filename):
                continue
            data = original.read(info)
            if info.filename == 'AndroidManifest.xml':
                data, changed = rename_in_manifest(data)
                # The package, its label, the task affinity of its developer UI and the authorities of its
                # three providers
                if OLD_PACKAGE not in changed or OLD_LABEL not in changed or len(changed) != 6:
                    raise ValueError(f'Unexpected names in the manifest of the WebView: {changed}')
            elif info.filename == 'resources.arsc':
                data = rename_in_resources(data)
            new_info = zipfile.ZipInfo(info.filename, info.date_time)
            new_info.compress_type = info.compress_type
            new_info.external_attr = info.external_attr
            renamed.writestr(new_info, data)
    # Like the original: the native library is mapped straight out of the APK, also on devices with 16K pages
    run(tools['zipalign'], '-P', '16', '-f', '4', unaligned, output)
    unaligned.unlink()
    run(tools['apksigner'], 'sign', '--key', key, '--cert', cert, '--v1-signing-enabled', 'false',
        '--v2-signing-enabled', 'true', '--v3-signing-enabled', 'true', '--v4-signing-enabled', 'false', output)
    run(tools['apksigner'], 'verify', output, stdout=subprocess.DEVNULL)
    run(tools['zipalign'], '-c', '-P', '16', '4', output, stdout=subprocess.DEVNULL)

    badging = run(tools['aapt2'], 'dump', 'badging', output, stdout=subprocess.PIPE).stdout.decode()
    package = re.search(r"^package: name='([^']+)' versionCode='(\d+)' versionName='([^']+)'", badging, re.M)
    manifest = run(tools['aapt2'], 'dump', 'xmltree', '--file', 'AndroidManifest.xml', output,
                   stdout=subprocess.PIPE).stdout.decode()
    label = re.findall(r"^application-label[^:]*:'([^']*)'", badging, re.M)
    if not label or set(label) != {NEW_LABEL}:
        raise ValueError(f'Renaming the label of the WebView did not work: {set(label)}')
    if not package or package[1] != NEW_PACKAGE or OLD_PACKAGE in manifest:
        raise ValueError('Renaming the WebView did not work')
    if 'com.android.webview.WebViewLibrary' not in manifest:
        raise ValueError('The APK does not declare a WebView library')
    with zipfile.ZipFile(source) as a, zipfile.ZipFile(output) as b:
        untouched = [n for n in a.namelist() if n.startswith(('lib/', 'assets/')) or n.endswith('.dex')]
        if any(a.getinfo(n).CRC != b.getinfo(n).CRC for n in untouched):
            raise ValueError('Code or assets of the WebView changed')
    return {'package': package[1], 'version_code': int(package[2]), 'version_name': package[3],
            'sha256': hashlib.sha256(output.read_bytes()).hexdigest()}


def create_overlay(output: Path, work: Path, tools: dict, key: Path, cert: Path):
    source = work / 'overlay'
    (source / 'res' / 'xml').mkdir(parents=True)
    (source / 'AndroidManifest.xml').write_text(OVERLAY_MANIFEST)
    (source / 'res' / 'xml' / 'config_webview_packages.xml').write_text(OVERLAY_CONFIG)
    run(tools['aapt2'], 'compile', '--dir', source / 'res', '-o', work / 'overlay.zip')
    run(tools['aapt2'], 'link', '-I', tools['android_jar'], '--manifest', source / 'AndroidManifest.xml',
        '--min-sdk-version', '34', '--target-sdk-version', '34', '-o', work / 'overlay-unsigned.apk', work / 'overlay.zip')
    run(tools['zipalign'], '-f', '4', work / 'overlay-unsigned.apk', output)
    run(tools['apksigner'], 'sign', '--key', key, '--cert', cert, '--min-sdk-version', '34', output)
    run(tools['apksigner'], 'verify', output, stdout=subprocess.DEVNULL)


def metadata_entry(path: str, directory: bool) -> str:
    timestamp = '2009-01-01T00:00:00Z'
    return f'''
[[entries]]
path = "/{path}"
file_type = "{'Directory' if directory else 'RegularFile'}"
file_mode = "{'755' if directory else '644'}"
atime = "{timestamp}"
ctime = "{timestamp}"
mtime = "{timestamp}"
crtime = "{timestamp}"

[entries.xattrs]
"security.selinux" = 'u:object_r:system_file:s0\\0'
'''


def load_metadata(path: Path) -> dict:
    # afsr lists the entries sorted, ours were appended
    metadata = tomllib.loads(path.read_text())
    metadata['entries'].sort(key=lambda entry: entry['path'])
    return metadata


def unpack(image: Path, directory: Path):
    directory.mkdir(parents=True)
    run('avbroot', 'avb', 'unpack', '--quiet', '--input', image, cwd=directory)
    run('afsr', 'unpack', '--input', directory / 'raw.img', cwd=directory)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--product', type=Path, required=True, help='product.img of the OTA')
    parser.add_argument('--output', type=Path, required=True, help='Directory for product.img, the APK and the info')
    parser.add_argument('--work', type=Path, required=True, help='Scratch directory, must not exist')
    parser.add_argument('--key', type=Path, required=True, help='Private key to sign with (PKCS #8, DER)')
    parser.add_argument('--cert', type=Path, required=True, help='Certificate of the key')
    parser.add_argument('--build-tools', type=Path, required=True, help='Android SDK build tools')
    parser.add_argument('--android-jar', type=Path, required=True, help='android.jar of an Android SDK platform')
    args = parser.parse_args()

    tools = {name: args.build_tools / name for name in ('aapt2', 'zipalign', 'apksigner')}
    tools['android_jar'] = args.android_jar
    work = args.work.resolve()
    work.mkdir(parents=True)
    args.output.mkdir(parents=True, exist_ok=True)

    image = work / 'image'
    unpack(args.product.resolve(), image)
    tree, metadata = image / 'fs_tree', image / 'fs_metadata.toml'
    # TrichromeWebView, or TrichromeWebViewDualArch on devices that still run 32 bit apps
    candidates = sorted(str(p.relative_to(tree)) for p in tree.glob('app/TrichromeWebView*/TrichromeWebView*.apk'))
    if len(candidates) != 1:
        raise ValueError(f'Expected exactly one Vanadium WebView in the image, found {candidates}')
    source_apk = candidates[0]
    reference = metadata_entry(source_apk, False).split('[[entries]]')[1]
    if reference not in metadata.read_text():
        raise ValueError(f'{source_apk} is not in the image the way it is expected')
    if (tree / SEED_DIR).exists() or (tree / OVERLAY_APK).exists() or not (tree / 'overlay').is_dir():
        raise ValueError('The image already has a WebView seed or no overlays')

    seed_apk = args.output / 'webview-seed.apk'
    info = create_seed_apk(tree / source_apk, seed_apk, work, tools, args.key, args.cert)
    (tree / SEED_DIR).mkdir()
    shutil.copyfile(seed_apk, tree / SEED_APK)
    create_overlay(tree / OVERLAY_APK, work, tools, args.key, args.cert)
    with metadata.open('a') as f:
        f.write(metadata_entry(SEED_DIR, True) + metadata_entry(SEED_APK, False) + metadata_entry(OVERLAY_APK, False))

    (image / 'raw.img').unlink()
    run('afsr', 'pack', '--output', image / 'raw.img', cwd=image)
    output = (args.output / 'product.img').resolve()
    # No key involved: the footers in an OTA are unsigned, the signature lives in vbmeta
    run('avbroot', 'avb', 'pack', '--quiet', '--output', output, '--recompute-size', cwd=image)
    run('avbroot', 'avb', 'verify', '--input', output, stdout=subprocess.DEVNULL)

    check = work / 'check'
    unpack(output, check)
    for path in (source_apk, SEED_APK, OVERLAY_APK):
        if (check / 'fs_tree' / path).read_bytes() != (tree / path).read_bytes():
            raise ValueError(f'{path} is not in the repacked image as it should be')
    if load_metadata(check / 'fs_metadata.toml') != load_metadata(metadata):
        raise ValueError('File system metadata changed while repacking')
    info.update(source=f'/product/{source_apk}', path=f'/product/{SEED_APK}', overlay=f'/product/{OVERLAY_APK}',
                size_before=args.product.stat().st_size, size_after=output.stat().st_size)
    (args.output / 'webview-seed.json').write_text(json.dumps(info, indent=2) + '\n')
    shutil.rmtree(work)
    print(f'Seeded {info["package"]} {info["version_name"]} into the product image: {json.dumps(info)}')


if __name__ == '__main__':
    main()
