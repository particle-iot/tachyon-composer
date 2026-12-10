#!/bin/bash
# Create the empty ESP image. make-uki.sh adds the unified kernel image.

set -euo pipefail

# 1) Create an empty 512MB image
dd if=/dev/zero of=efi.img bs=1M count=512

# 2) Format as FAT32 with 4K logical sectors for 4Kn target devices
mkfs.vfat -F 32 -S 4096 efi.img

# 3) The directory the firmware loads bootaa64.efi from
mmd -i efi.img ::/EFI ::/EFI/BOOT
