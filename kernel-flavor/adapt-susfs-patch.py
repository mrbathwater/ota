#!/usr/bin/env python3
"""Adapt the SUSFS GKI patch to context drift in the GrapheneOS kernel tree.

The SUSFS patch is written against Google's android14-6.1 branch. GrapheneOS'
kernel_common-6.1 is that branch plus hardening and a newer LTS sublevel, so a
few hunks fail to apply only because a *context* line (a line the patch neither
adds nor removes) differs.

Every entry in ADAPTATIONS rewrites context lines of exactly one hunk so that
they match what the kernel tree really contains. No added or removed line is
ever touched, and an adaptation is only used when the kernel file contains the
drifted text. The result still has to pass a strict `git apply --check` in
build-kernel.sh, so unknown drift fails the build instead of producing a
half-patched kernel.
"""
import argparse
import sys
from pathlib import Path

# (file the hunk belongs to, text that must be in the kernel file for the
#  adaptation to be relevant, context as written in the patch, context as it has
#  to look for this kernel). Patch context lines start with a single space.
ADAPTATIONS = [
    (
        'fs/exec.c',
        '#include <linux/coredump.h>\n#include <linux/random.h>\n',
        ' #include <linux/coredump.h>\n+#ifdef CONFIG_KSU_SUSFS\n+#include <linux/susfs_def.h>\n+#endif\n \n',
        ' #include <linux/coredump.h>\n+#ifdef CONFIG_KSU_SUSFS\n+#include <linux/susfs_def.h>\n+#endif\n #include <linux/random.h>\n \n',
    ),
    (
        'fs/namespace.c',
        '#include "internal.h"\n#include <trace/hooks/blk.h>\n',
        ' #include "pnode.h"\n #include "internal.h"\n \n+#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n',
        ' #include "pnode.h"\n #include "internal.h"\n #include <trace/hooks/blk.h>\n \n+#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n',
    ),
    (
        'fs/namespace.c',
        '\tmnt->mnt.mnt_flags &= ~(MNT_WRITE_HOLD|MNT_MARKED|MNT_INTERNAL|MNT_UMOUNT);\n',
        ' \tmnt->mnt.mnt_flags &= ~(MNT_WRITE_HOLD|MNT_MARKED|MNT_INTERNAL);\n',
        ' \tmnt->mnt.mnt_flags &= ~(MNT_WRITE_HOLD|MNT_MARKED|MNT_INTERNAL|MNT_UMOUNT);\n',
    ),
    # The following ones are only needed for newer SUSFS (seen with v2.4.0), whose hunks have this context
    (
        'fs/stat.c',
        '\t\t\t\t  STATX_ATTR_DAX |\n\t\t\t\t  STATX_ATTR_VERITY);\n',
        ' \t\t\t\t  STATX_ATTR_DAX);\n \n \tmnt_userns = mnt_user_ns(path->mnt);\n+#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT\n',
        ' \t\t\t\t  STATX_ATTR_VERITY);\n \n \tmnt_userns = mnt_user_ns(path->mnt);\n+#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT\n',
    ),
    (
        'fs/stat.c',
        '\terror = vfs_getattr(&path, stat, request_mask, flags);\n\tif (error)\n\t\tgoto out_path;\n',
        ' \terror = vfs_getattr(&path, stat, request_mask, flags);\n \n+#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT\n',
        ' \terror = vfs_getattr(&path, stat, request_mask, flags);\n \tif (error)\n \t\tgoto out_path;\n \n+#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT\n',
    ),
    (
        'security/selinux/selinuxfs.c',
        '#include "ima.h"\n#include "ss/services.h"\n#include "ss/symtab.h"\n',
        ' #include "ima.h"\n \n+#ifdef CONFIG_KSU_SUSFS\n',
        ' #include "ima.h"\n #include "ss/services.h"\n #include "ss/symtab.h"\n \n+#ifdef CONFIG_KSU_SUSFS\n',
    ),
]


def split_files(patch):
    """Split a patch into per-file sections, keyed by the b/ path."""
    sections, current = [], None
    for line in patch.splitlines(keepends=True):
        if line.startswith('diff --git '):
            current = [line.split(' b/', 1)[1].strip(), []]
            sections.append(current)
        if current is None:
            if line.strip():
                raise ValueError('Patch does not start with a "diff --git" header')
            continue  # Blank lines before the first header
        current[1].append(line)
    return [(name, ''.join(lines)) for name, lines in sections]


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--kernel', type=Path, required=True, help='Kernel source tree')
    parser.add_argument('--patch', type=Path, required=True, help='Original SUSFS patch')
    parser.add_argument('--output', type=Path, required=True, help='Adapted patch')
    args = parser.parse_args()

    applied = 0
    out = []
    for name, section in split_files(args.patch.read_text()):
        for target, marker, old, new in ADAPTATIONS:
            if target != name:
                continue
            source = (args.kernel / target).read_text()
            if marker not in source:
                continue  # This kernel does not have the drift, leave the hunk alone
            if section.count(old) == 0:
                continue  # This SUSFS version has no hunk with that context. The strict apply decides if that is fine.
            if section.count(old) != 1:
                sys.exit(f'{target}: expected at most one occurrence of the context to adapt, '
                         f'found {section.count(old)}. The SUSFS patch changed, review ADAPTATIONS.')
            section = section.replace(old, new)
            applied += 1
            print(f'adapted context in {target}: {marker.strip().splitlines()[-1]}')
        out.append(section)

    args.output.write_text(''.join(out))
    print(f'{applied} context adaptation(s) written to {args.output}')


if __name__ == '__main__':
    main()
