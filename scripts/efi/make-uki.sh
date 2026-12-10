#!/bin/bash
# Build the unified kernel image (UKI) from the finished rootfs and put it on
# the ESP image as EFI/BOOT/bootaa64.efi, the file the Tachyon UEFI starts.
#
# Usage: make-uki.sh <rootfs.ext4> <efi.img> <uki-out>
#
# A UKI is one EFI executable: the systemd EFI stub joined with the kernel, the
# initramfs and the kernel command line. The firmware loads it directly, so
# there is no boot loader and nothing at boot reads a kernel from the rootfs.
#
# All inputs come from the rootfs after the overlay stack has run: the kernel
# that /boot/vmlinuz points to, its initramfs (it carries the scripts that pick
# the root and firmware partitions of the booted slot) and the stub installed
# by the systemd-boot-efi package. The kernel in the UKI therefore matches
# /lib/modules of the same image.
#
# The UKI is the same for both slots. It is also left at <uki-out> so that an
# update package can install it into the other slot's ESP.

set -euo pipefail

ROOTFS="${1:?usage: make-uki.sh <rootfs.ext4> <efi.img> <uki-out>}"
EFI_IMG="${2:?usage: make-uki.sh <rootfs.ext4> <efi.img> <uki-out>}"
UKI_OUT="${3:?usage: make-uki.sh <rootfs.ext4> <efi.img> <uki-out>}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PARTITION_XML="${SCRIPT_DIR}/../assemble/config/partition_ext.xml"

# Kernel command line built into the UKI.
#   root=PARTLABEL=system_a  The initramfs replaces it with the system partition
#                            of the booted slot, so one UKI serves both slots.
#   rootflags=...            Mount options of the root filesystem; fstab has no
#                            root entry because the root device depends on the slot.
#   panic=10                 Reboot 10 s after a kernel panic, or after the
#                            initramfs fails to mount the root, instead of
#                            stopping there. A newly installed slot that cannot
#                            start has to reboot to use up its trial attempts
#                            before the boot firmware returns to the other slot.
CMDLINE="root=PARTLABEL=system_a rootflags=noatime,errors=remount-ro,commit=30 rw console=ttyMSM0,115200n8 rootwait panic=10"

die() { echo "ERROR: $*" >&2; exit 1; }

# root= must name, by label, a partition of the table shipped beside it.
#
# root=/dev/sdaN is the failure this guards against: partition indices shift
# whenever anything is added ahead of them. Adding misc to LUN 0 moved system
# from sda3 to sda4, and the stale root=/dev/sda3 handed the kernel a 1MiB
# partition with no filesystem -- the board flashed cleanly, then stopped in
# initramfs with "No init found". A label does not move.
check_root() {
  local root label
  root="$(grep -oE '(^| )root=[^[:space:]]+' <<<"$CMDLINE" | head -1 | tr -d ' ' || true)"
  case "$root" in
    root=PARTLABEL=*)
      label="${root#root=PARTLABEL=}"
      [ -r "$PARTITION_XML" ] || die "cannot read $PARTITION_XML to verify '$root'"
      grep -q "label=\"${label}\"" "$PARTITION_XML" \
        || die "the command line boots root=PARTLABEL=${label}, but $PARTITION_XML has no partition with that label"
      echo "OK: root=PARTLABEL=${label} matches a partition in the table"
      ;;
    *)
      die "the command line must select the root with root=PARTLABEL=<label> (found '${root:-nothing}')"
      ;;
  esac
}
check_root

[ -f "$ROOTFS" ]  || die "missing rootfs image $ROOTFS"
[ -f "$EFI_IMG" ] || die "missing ESP image $EFI_IMG"
UKIFY="$(command -v ukify || true)"
[ -n "$UKIFY" ] || UKIFY=/usr/lib/systemd/ukify
[ -x "$UKIFY" ] || die "ukify not found (package systemd-ukify)"

work="$(mktemp -d)"
mnt="$work/mnt"; mkdir -p "$mnt"
cleanup() { sudo umount "$mnt" 2>/dev/null || true; rm -rf "$work"; }
trap cleanup EXIT

sudo mount -o ro,loop "$ROOTFS" "$mnt"

# /boot/vmlinuz is the link the kernel packages keep on the newest installed kernel.
link="$(sudo readlink "$mnt/boot/vmlinuz" || true)"
[ -n "$link" ] || die "$ROOTFS has no /boot/vmlinuz link, cannot tell which kernel to boot"
ver="$(basename "$link")"; ver="${ver#vmlinuz-}"
stub="$mnt/usr/lib/systemd/boot/efi/linuxaa64.efi.stub"
sudo test -f "$mnt/boot/vmlinuz-$ver"    || die "missing /boot/vmlinuz-$ver in $ROOTFS"
sudo test -f "$mnt/boot/initrd.img-$ver" || die "missing /boot/initrd.img-$ver in $ROOTFS"
sudo test -d "$mnt/usr/lib/modules/$ver" || die "missing /lib/modules/$ver in $ROOTFS"
sudo test -f "$stub" || die "missing ${stub#"$mnt"} in $ROOTFS (the overlay stack must install systemd-boot-efi)"

sudo cat "$mnt/boot/vmlinuz-$ver"     > "$work/vmlinuz"
sudo cat "$mnt/boot/initrd.img-$ver"  > "$work/initrd.img"
sudo cat "$stub"                      > "$work/linuxaa64.efi.stub"
sudo cat "$mnt/usr/lib/os-release"    > "$work/os-release"
sudo umount "$mnt"

# Ubuntu ships the arm64 kernel gzip-compressed; the stub starts a plain EFI image.
if [ "$(head -c 2 "$work/vmlinuz" | od -An -tx1 | tr -d ' \n')" = "1f8b" ]; then
  gzip -dc "$work/vmlinuz" > "$work/Image"
else
  mv "$work/vmlinuz" "$work/Image"
fi
[ "$(head -c 2 "$work/Image")" = "MZ" ] || die "/boot/vmlinuz-$ver is not an EFI image"

"$UKIFY" build \
  --linux="$work/Image" \
  --initrd="$work/initrd.img" \
  --cmdline="$CMDLINE" \
  --os-release="@$work/os-release" \
  --uname="$ver" \
  --stub="$work/linuxaa64.efi.stub" \
  --output="$UKI_OUT"

# Put it on the ESP and read it back.
mcopy -o -i "$EFI_IMG" "$UKI_OUT" ::/EFI/BOOT/bootaa64.efi
mcopy -i "$EFI_IMG" ::/EFI/BOOT/bootaa64.efi "$work/readback.efi"
cmp -s "$UKI_OUT" "$work/readback.efi" || die "the UKI read back from $EFI_IMG differs from $UKI_OUT"

echo "OK: UKI for kernel $ver, $(stat -c %s "$UKI_OUT") bytes -> $UKI_OUT and $EFI_IMG:/EFI/BOOT/bootaa64.efi"
