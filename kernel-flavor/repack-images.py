#!/usr/bin/env python3
"""Put a self-built kernel and its modules into the partition images of an official OTA.

A kernel only loads modules that were built for exactly this kernel and signed with the key that was generated
during its build. So the kernel image and every single module have to be replaced together, in every partition
that carries them:

  boot                the kernel itself (the ramdisk and the boot header stay untouched)
  vendor_boot or      modules for first stage init, in a ramdisk (fragment). Which of the two depends on the
  vendor_kernel_boot  device: Pixel 6 has them in vendor_boot, Pixel 9 in vendor_kernel_boot.
  vendor_dlkm         the device's other modules, in an ext4 file system
  system_dlkm         the generic (GKI) modules on newer devices, in an ext4 file system

Every image found in the directory of original images is handled according to its name. Which partitions of a
device carry kernel bits is defined in rooted-ota.sh (kernelPartitions).

Everything else in these images (files, permissions, SELinux labels, device trees, command line, AVB properties)
is kept exactly as GrapheneOS built it. The resulting images carry an unsigned AVB footer, they are meant for
"avbroot ota patch --replace <partition> <image>", which signs them. No private key is needed here.

Requires avbroot, afsr, lz4 and openssl in the PATH.
"""
import argparse
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

MODULE_SIGNATURE_MAGIC = b'~Module signature appended~\n'
LZ4_LEGACY_MAGIC = bytes.fromhex('02214c18')


def run(*args, cwd=None, stdout=None):
    subprocess.run([str(a) for a in args], cwd=cwd, check=True, stdout=stdout)


def modinfo(module: bytes, key: str) -> str:
    """Read a field of the .modinfo section. Avoids depending on the host's kmod."""
    match = re.search(rb'(?:^|\0)' + key.encode() + rb'=([^\0]*)\0', module)
    if not match:
        raise ValueError(f'No {key} in module')
    return match[1].decode()


def kernel_certificates(image: bytes, work: Path) -> Path:
    """The X.509 certificates built into the kernel are what it accepts module signatures from."""
    pem = b''
    candidate = work / 'candidate.der'
    for match in re.finditer(b'\x30\x82', image):
        size = int.from_bytes(image[match.start() + 2:match.start() + 4], 'big') + 4
        if not 500 <= size <= 4096:
            continue
        candidate.write_bytes(image[match.start():match.start() + size])
        result = subprocess.run(['openssl', 'x509', '-inform', 'DER', '-in', candidate, '-outform', 'PEM'],
                                capture_output=True)
        if result.returncode == 0:
            pem += result.stdout
    candidate.unlink(missing_ok=True)
    if not pem:
        raise ValueError('No X.509 certificate found in the kernel image')
    certs = work / 'kernel-certs.pem'
    certs.write_bytes(pem)
    return certs


def load_new_modules(dist: Path, work: Path) -> tuple[dict[str, bytes], str]:
    """Load the built modules and prove that the built kernel will accept each of them."""
    image = (dist / 'Image').read_bytes()
    with (work / 'Image.decompressed').open('wb') as f:
        run('lz4', '-d', '-c', dist / 'Image.lz4', stdout=f)
    if (work / 'Image.decompressed').read_bytes() != image:
        raise ValueError('Image.lz4 is not the compressed form of Image')
    (work / 'Image.decompressed').unlink()

    release = re.search(rb'Linux version (\S+) ', image)
    if not release:
        raise ValueError('No release string in the kernel image')
    release = release[1].decode()
    certs = kernel_certificates(image, work)

    modules = {}
    for path in sorted(dist.glob('*.ko')):
        data = path.read_bytes()
        if modinfo(data, 'vermagic').split()[0] != release:
            raise ValueError(f'{path.name} was built for {modinfo(data, "vermagic")}, not for {release}')
        if not data.endswith(MODULE_SIGNATURE_MAGIC):
            raise ValueError(f'{path.name} is not signed')
        # struct module_signature: algo, hash, id_type, signer_len, key_id_len, 3 bytes padding, sig_len (be32)
        trailer = data[-len(MODULE_SIGNATURE_MAGIC) - 12:-len(MODULE_SIGNATURE_MAGIC)]
        if trailer[2] != 2:  # PKEY_ID_PKCS7
            raise ValueError(f'{path.name} has an unsupported signature type')
        end = len(data) - len(MODULE_SIGNATURE_MAGIC) - 12
        start = end - int.from_bytes(trailer[8:12], 'big')
        (work / 'module.content').write_bytes(data[:start])
        (work / 'module.p7s').write_bytes(data[start:end])
        result = subprocess.run(
            ['openssl', 'cms', '-verify', '-binary', '-inform', 'DER', '-in', work / 'module.p7s',
             '-content', work / 'module.content', '-certfile', certs, '-nointern', '-noverify', '-out', '/dev/null'],
            capture_output=True, text=True)
        if result.returncode != 0:
            raise ValueError(f'{path.name} is not signed by a key of this kernel: {result.stderr.strip()}')
        modules[path.name] = data
    for name in ['module.content', 'module.p7s']:
        (work / name).unlink(missing_ok=True)
    if not modules:
        raise ValueError(f'No modules in {dist}')
    return modules, release


def replace_modules(tree: Path, new_modules: dict[str, bytes]) -> list[str]:
    """Replace every module below tree with its rebuilt counterpart. Returns the replaced file names."""
    replaced = []
    for path in sorted(tree.rglob('*.ko')):
        if path.name not in new_modules:
            raise ValueError(f'{path.name} is part of the OTA but was not built. Refusing to keep a module '
                             'of the original kernel, it could never be loaded.')
        old, new = path.read_bytes(), new_modules[path.name]
        # modules.dep and modules.load are kept from the OTA, so the dependencies must not have changed
        if sorted(modinfo(old, 'depends').split(',')) != sorted(modinfo(new, 'depends').split(',')):
            raise ValueError(f'{path.name}: dependencies changed from "{modinfo(old, "depends")}" '
                             f'to "{modinfo(new, "depends")}"')
        path.write_bytes(new)
        replaced.append(path.name)
    return replaced


def verify_tree(tree: Path, new_modules: dict[str, bytes], expected: list[str]):
    found = sorted(tree.rglob('*.ko'))
    if [p.name for p in found] != expected:
        raise ValueError('Repacked image does not contain the expected modules')
    for path in found:
        if path.read_bytes() != new_modules[path.name]:
            raise ValueError(f'{path.name} differs after repacking')


def unpack_avb(image: Path, directory: Path):
    directory.mkdir(parents=True)
    run('avbroot', 'avb', 'unpack', '--quiet', '--input', image, cwd=directory)


def pack_avb(image: Path, directory: Path, recompute_size=False):
    # The footers in an OTA are unsigned (the signature lives in vbmeta), so no key is involved
    run('avbroot', 'avb', 'pack', '--quiet', '--output', image, *(['--recompute-size'] if recompute_size else []),
        cwd=directory)
    run('avbroot', 'avb', 'verify', '--input', image, stdout=subprocess.DEVNULL)


def repack_boot(original: Path, output: Path, work: Path, dist: Path) -> dict:
    unpack_avb(original, work)
    run('avbroot', 'boot', 'unpack', '--quiet', '--input', work / 'raw.img', cwd=work)
    old = (work / 'kernel.img').read_bytes()
    new = (dist / 'Image.lz4').read_bytes()
    # The bootloader has to be able to decompress it, so stick to the format of the original kernel
    if old[:4] != LZ4_LEGACY_MAGIC or new[:4] != LZ4_LEGACY_MAGIC:
        raise ValueError('Kernel of the OTA and the built kernel are not both lz4 (legacy) compressed')
    with (work / 'kernel.decompressed').open('wb') as f:
        run('lz4', '-d', '-c', work / 'kernel.img', stdout=f)
    old_release = re.search(rb'Linux version (\S+) ', (work / 'kernel.decompressed').read_bytes())
    (work / 'kernel.decompressed').unlink()
    (work / 'kernel.img').write_bytes(new)
    run('avbroot', 'boot', 'pack', '--quiet', '--output', work / 'raw.img', cwd=work)
    pack_avb(output, work)
    return {'kernel_release_before': old_release[1].decode() if old_release else None,
            'kernel_size_before': len(old), 'kernel_size_after': len(new)}


def repack_ramdisks(original: Path, output: Path, work: Path, new_modules: dict[str, bytes], placed: set) -> dict:
    unpack_avb(original, work)
    run('avbroot', 'boot', 'unpack', '--quiet', '--input', work / 'raw.img', cwd=work)
    report = {}
    for ramdisk in sorted(work.glob('ramdisk.img.*')):
        directory = work / (ramdisk.name + '.unpacked')
        directory.mkdir()
        run('avbroot', 'cpio', 'unpack', '--quiet', '--input', ramdisk, cwd=directory)
        replaced = replace_modules(directory / 'cpio_tree', new_modules)
        if not replaced:
            continue  # Ramdisk fragment without modules stays byte for byte the same
        run('avbroot', 'cpio', 'pack', '--quiet', '--output', ramdisk, cwd=directory)
        check = work / (ramdisk.name + '.check')
        check.mkdir()
        run('avbroot', 'cpio', 'unpack', '--quiet', '--input', ramdisk, cwd=check)
        verify_tree(check / 'cpio_tree', new_modules, replaced)
        placed.update(replaced)
        report[ramdisk.name] = len(replaced)
    if not report:
        raise ValueError(f'No modules found in {original.name}')
    run('avbroot', 'boot', 'pack', '--quiet', '--output', work / 'raw.img', cwd=work)
    pack_avb(output, work)
    return {'modules_replaced': report}


def repack_ext(original: Path, output: Path, work: Path, new_modules: dict[str, bytes], placed: set) -> dict:
    unpack_avb(original, work)
    if (work / 'raw.img').read_bytes()[0x438:0x43a] != b'\x53\xef':
        raise ValueError(f'{original.name} is not an ext4 file system')
    run('afsr', 'unpack', '--input', work / 'raw.img', cwd=work)
    replaced = replace_modules(work / 'fs_tree', new_modules)
    if not replaced:
        raise ValueError(f'No modules found in {original.name}')
    (work / 'raw.img').unlink()
    run('afsr', 'pack', '--output', work / 'raw.img', cwd=work)
    # The module sizes changed, so the hash tree and with it the image size have to be recomputed
    pack_avb(output, work, recompute_size=True)

    check = work / 'check'
    unpack_avb(output, check)
    run('afsr', 'unpack', '--input', check / 'raw.img', cwd=check)
    verify_tree(check / 'fs_tree', new_modules, replaced)
    placed.update(replaced)
    if (check / 'fs_metadata.toml').read_text() != (work / 'fs_metadata.toml').read_text():
        raise ValueError(f'{original.name}: file system metadata changed while repacking')
    return {'modules_replaced': len(replaced), 'size_before': original.stat().st_size,
            'size_after': output.stat().st_size}


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--original', type=Path, required=True,
                        help='Directory with the images of the OTA that carry the kernel or modules')
    parser.add_argument('--dist', type=Path, required=True, help='Directory with Image, Image.lz4 and *.ko')
    parser.add_argument('--work', type=Path, required=True, help='Scratch directory, must not exist')
    parser.add_argument('--output', type=Path, required=True, help='Directory for the repacked images')
    args = parser.parse_args()
    original, dist, work, output = (p.resolve() for p in (args.original, args.dist, args.work, args.output))

    work.mkdir(parents=True)
    output.mkdir(parents=True, exist_ok=True)

    new_modules, release = load_new_modules(dist, work)
    report = {'kernel_release': release, 'modules_built_and_verified': len(new_modules)}
    images = sorted(original.glob('*.img'))
    if 'boot' not in [image.stem for image in images] or len(images) < 3:
        raise ValueError(f'Expected boot.img and the images with modules in {original}')
    placed = set()
    for image in images:
        name = image.stem
        if name == 'boot':
            report[name] = repack_boot(image, output / image.name, work / name, dist)
        elif name in ('vendor_boot', 'vendor_kernel_boot'):
            report[name] = repack_ramdisks(image, output / image.name, work / name, new_modules, placed)
        elif name.endswith('_dlkm'):
            report[name] = repack_ext(image, output / image.name, work / name, new_modules, placed)
        else:
            raise ValueError(f'Do not know how to put a kernel or modules into {image.name}')
    # A module of the build that is in none of the images is normal (the build is for a family of devices),
    # more than a few would mean that a partition with modules is missing in the list
    report['modules_not_on_device'] = sorted(name for name in new_modules if name not in placed)

    if report['boot']['kernel_release_before'] != release:
        # Not an error: the kernel of a security preview release can be built from sources that are not public yet
        print(f'NOTE: the kernel of the OTA is {report["boot"]["kernel_release_before"]}, the built one is {release}',
              file=sys.stderr)
    (output / 'repack-report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))
    shutil.rmtree(work)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, subprocess.CalledProcessError) as e:
        sys.exit(f'Repacking failed: {e}')
