#!/bin/bash
# Build a signed A/B update package (.swu) from an assembled factory image directory.
#
# The package carries what the factory image flashes into slot A: the root
# filesystem, the UKI (taken out of the ESP image), the device tree (taken out
# of the dtb image) and every firmware image. A board updated with the package
# ends up with the same release as a board flashed with the factory image.
#
# Which file goes to which partition is read from the rawprogram*.xml the
# assembler wrote, so there is no second list to keep in step. The release
# version, the distribution and the region are read from the root filesystem.
# Packaging and signing are done by mk-swu.py of tachyon-overlays
# (overlays/add-ab-ota/tools); ab-update.sh from there goes into the package.
#
# Usage: make-swu.sh <factory dir> <tachyon-overlays dir> <signing key> <signing cert> <output.swu> [work dir]
#   work dir: empty or new; takes about half the size of the root filesystem.
set -euo pipefail

[ $# -ge 5 ] || { sed -n '2,17p' "$0"; exit 1; }
FACTORY=$(realpath "$1"); OVERLAYS=$(realpath "$2"); KEY=$(realpath "$3"); CERT=$(realpath "$4"); OUT=$(realpath -m "$5")
W=$(realpath -m "${6:-$(mktemp -d)}")
TOOLS="$OVERLAYS/overlays/add-ab-ota/tools"
for t in python3 debugfs mcopy zstd cpio openssl; do
  command -v "$t" >/dev/null || { echo "ERROR: $t not found" >&2; exit 1; }
done
[ -f "$TOOLS/mk-swu.py" ] && [ -f "$TOOLS/ab-update.sh" ] || { echo "ERROR: no add-ab-ota tools under $OVERLAYS" >&2; exit 1; }
mkdir -p "$W"
[ -z "$(ls -A "$W")" ] || { echo "ERROR: work dir $W is not empty" >&2; exit 1; }

# "<label> <file>" for every slot A partition the factory image writes.
MAP=$(python3 - "$FACTORY" <<'PY'
import glob, sys, xml.etree.ElementTree as ET
seen = {}
for x in sorted(glob.glob(sys.argv[1] + '/rawprogram[0-9].xml')):
    for p in ET.parse(x).getroot().iter('program'):
        label, name = p.get('label', ''), p.get('filename', '')
        if label.endswith('_a') and name:
            if seen.setdefault(label, name) != name:
                sys.exit('ERROR: %s is written from two different files' % label)
for label, name in seen.items():
    print(label, name)
PY
)
file_of() {
  local f; f=$(awk -v l="$1" '$1 == l { print $2 }' <<<"$MAP")
  [ -n "$f" ] && [ -f "$FACTORY/$f" ] || { echo "ERROR: the factory image has no file for $1" >&2; exit 1; }
  echo "$FACTORY/$f"
}
ROOTFS=$(file_of system_a); EFI_IMG=$(file_of efi_a); DTB_IMG=$(file_of dtb_a)

# Release identity, from the root filesystem itself.
J=$(debugfs -R 'cat /etc/particle/distro_versions.json' "$ROOTFS" 2>/dev/null)
field() { sed -n "/\"distro\"/,/}/ s/.*\"$1\": *\"\([^\"]*\)\".*/\1/p" <<<"$J" | head -n 1; }
VERSION=$(field version); DIST=$(field distribution); REGION=$(field region)
[ -n "$VERSION" ] && [ -n "$DIST" ] && [ -n "$REGION" ] || { echo "ERROR: no version, distribution or region in /etc/particle/distro_versions.json of $ROOTFS" >&2; exit 1; }
echo "release $VERSION for $DIST-$REGION"
echo "$DIST-$REGION" > "$W/compat"

# Root filesystem. cpio cannot hold a member of 4 GiB or more, so it travels in
# pieces of 3 GiB that are compressed one by one.
CHUNK=$((3 * 1024 * 1024 * 1024))
echo "$CHUNK" > "$W/rootfs.chunk.size"
stat -L -c %s "$ROOTFS" > "$W/rootfs.raw.size"
sha256sum < "$ROOTFS" | cut -c1-64 > "$W/rootfs.raw.sha256"
split -b "$CHUNK" -d -a 2 --filter='zstd -q -T0 -3 > "$FILE"' "$ROOTFS" "$W/rootfs.ext4.zst."

# UKI and device tree, as files.
mcopy -i "$EFI_IMG" ::/EFI/BOOT/bootaa64.efi "$W/bootaa64.efi"
mcopy -i "$DTB_IMG" ::/combined-dtb.dtb "$W/combined-dtb.dtb"

# Firmware: <partition>.img for mk-swu.py. XBL and xbl_config sit in the boot LUs.
FW=""
while read -r label name; do
  case "$label" in
    system_a|efi_a|dtb_a) continue ;;
  esac
  cp "$FACTORY/$name" "$W/${label%_a}.img"; FW="$FW ${label%_a}.img"
done <<<"$MAP"

cp "$TOOLS/ab-update.sh" "$W/"
python3 "$TOOLS/mk-swu.py" "$W" "$VERSION" "$KEY" "$CERT" "$OUT"

# mk-swu.py only takes the firmware partitions it knows. Nothing the factory
# image writes may be missing from the package.
NAMES=$(cpio -t --quiet < "$OUT")
for f in $FW; do
  grep -qx "$f" <<<"$NAMES" || { echo "ERROR: $f is flashed by the factory image but is not in the package (mk-swu.py does not know this partition)" >&2; exit 1; }
done
echo "OK: $OUT ($(stat -c %s "$OUT") bytes), firmware:$FW"
