#!/usr/bin/env bash
#
# Boots the built kernel in QEMU and asks KernelSU and SUSFS for their versions, see smoke-test/init.c.
#
# This is not the phone: none of the Pixel's hardware or modules are involved and Android never starts. It catches
# a kernel that does not boot at all or whose root and hiding code falls over on first use, before such a kernel
# is signed and offered to a device with a locked bootloader.
#
# Requires qemu-system-aarch64, aarch64-linux-gnu-gcc (with a static libc) and cpio.
# Usage: smoke-test.sh <output dir of build-kernel.sh>

set -o nounset -o pipefail -o errexit

OUT_DIR=${1:?Usage: $0 <output dir of build-kernel.sh>}
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

info() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$OUT_DIR/kernel-info.json" "$1"; }

mkdir "$WORK_DIR/root"
aarch64-linux-gnu-gcc -static -O1 -Wall -o "$WORK_DIR/root/init" "$SCRIPT_DIR/smoke-test/init.c"
# The tool that configures SUSFS on the device, and what it is asked to make uname report: the identity of the
# stock kernel if the build knows it, else something made up. One value per line, they contain spaces.
cp "$OUT_DIR/ksu_susfs" "$WORK_DIR/root/ksu_susfs"
{
  r=$(info stock_kernel_release); echo "${r:-9.9.9-smoke-test}"
  v=$(info stock_kernel_version); echo "${v:-#1 SMP PREEMPT smoke test}"
  # Third line: whether the kernel has these as its own default, applied when the first zygote starts
  if [[ -n "$r" ]]; then echo default; else echo none; fi
} > "$WORK_DIR/root/uname"
# A stand-in for the zygote: KernelSU watches for /system/bin/app_process being executed with -Xzygote
mkdir -p "$WORK_DIR/root/system/bin"
cp "$WORK_DIR/root/init" "$WORK_DIR/root/system/bin/app_process"
(cd "$WORK_DIR/root" && mkdir dev && find . | cpio --quiet -o -H newc -R 0:0 | gzip > "$WORK_DIR/initramfs.cpio.gz")

# Unknown parameters with a value are passed to init as environment variables
append="console=ttyAMA0 panic=-1 expected_release=$(info kernel_release)"
append+=" expected_ksu=$(info ksu_version) expected_susfs=$(info susfs_version)"

# -cpu max without the (slow to emulate) default pointer authentication algorithm
timeout 600 qemu-system-aarch64 -machine virt,gic-version=3 -cpu max,pauth-impdef=on -smp 2 -m 2048 \
  -nographic -no-reboot -nic none -kernel "$OUT_DIR/dist/Image" -initrd "$WORK_DIR/initramfs.cpio.gz" \
  -append "$append" < /dev/null | tee "$WORK_DIR/console.log" | grep --line-buffered -a 'KERNEL-SMOKE' || true

if grep -a -q '^KERNEL-SMOKE: PASS' "$WORK_DIR/console.log"; then
  echo "Smoke test passed"
else
  echo "Smoke test FAILED. Last lines of the console:" >&2
  tail -n 60 "$WORK_DIR/console.log" >&2
  exit 1
fi
