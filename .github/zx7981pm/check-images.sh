#!/usr/bin/env bash
# In the OpenWrt build root, after make world.
set -euo pipefail
shopt -s nullglob
out=bin/targets/mediatek/filogic
factory=("$out"/*zx7981pm*factory.bin)
upgrade=("$out"/*zx7981pm*sysupgrade.bin)
manifest=("$out"/*.manifest)
[[ ${#factory[@]} -eq 1 && ${#upgrade[@]} -eq 1 && ${#manifest[@]} -ge 1 ]] ||
    { echo "Expected a ZX7981PM factory and sysupgrade pair plus build manifest" >&2; exit 1; }
inputs=("$factory" "$upgrade" "${manifest[@]}" "$out"/{feeds,config,version}.buildinfo)
for item in "${inputs[@]}"; do
    [[ -s "$item" ]] || { echo "Empty or missing $item" >&2; exit 1; }
done
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
staging_dir/host/bin/fwtool -i "$work/meta.json" "$upgrade"
python3 - "$work/meta.json" "$factory" "$upgrade" "$work/root.squashfs" <<'PY'
import json, struct, sys, tarfile, zlib
from pathlib import Path

meta, factory, upgrade, rootfs = map(Path, sys.argv[1:])
def check(value, err):
    if not value:
        sys.exit(err)

info = json.loads(meta.read_text())
key = "new_supported_devices" if info.get("compat_version", "1.0") != "1.0" else "supported_devices"
check("zhixin,zx7981pm" in info[key] and info["version"]["target"] == "mediatek/filogic", "Image metadata mismatch")
peb = 128 * 1024
size = factory.stat().st_size
check(0 < size <= 115328 * 1024 and size % peb == 0, "Factory size mismatch")
# Device/zhixin_zx7981pm uses ubinize -E 5. Each terminator carries
# an EC header with an EOF tag and no VID header or volume payload.
eof_blocks = 5
layout = 0x7fffefff
parts = {0: {}, 1: {}, layout: {}}
def header_ok(header, magic):
    return (header[:5] == magic + b"\x01" and
            zlib.crc32(header[:60]) ^ 0xffffffff == struct.unpack_from(">I", header, 60)[0])

with factory.open("rb") as handle:
    for offset in range(0, size, peb):
        blk = handle.read(peb)
        check(header_ok(blk[:64], b"UBI#") and struct.unpack_from(">II", blk, 16) == (2048, 4096), f"Bad EC header at {offset}")
        if offset >= size - eof_blocks * peb:
            check(blk[5:8] == b"EOF" and blk[64:] == b"\xff" * (peb - 64), f"Bad UBI terminator at {offset}")
            continue
        check(blk[5:8] != b"EOF" and header_ok(blk[2048:2112], b"UBI!"), f"Bad VID header at {offset}")
        vol_id, lnum = struct.unpack_from(">II", blk, 2056)
        check(vol_id in parts, f"Unexpected volume at {offset}")
        check(lnum not in parts[vol_id], "Duplicate logical erase block")
        parts[vol_id][lnum] = blk[4096:]
check(parts[layout].keys() == {0, 1} and parts[layout][0] == parts[layout][1], "Invalid UBI layout copies")
with tarfile.open(upgrade, "r:") as archive:
    for vol, name in enumerate(["kernel", "root"]):
        member = archive.extractfile(f"sysupgrade-zhixin_zx7981pm/{name}")
        data = member.read()
        check(data, f"Missing sysupgrade {name}")
        if vol == 1:
            check(data[:4] == b"hsqs", "Bad squashfs magic")
            rootfs.write_bytes(data)
            # sysupgrade-tar.sh pads squashfs with zeros to the next KiB.
            used = struct.unpack_from("<Q", data, 40)[0]
            check(96 <= used <= len(data), "Invalid squashfs length")
            data = data[:used]
        check(parts[vol].keys() == set(range(len(parts[vol]))), f"Non-contiguous {name}")
        same = b"".join(parts[vol][i] for i in range(len(parts[vol]))).startswith(data)
        check(same, f"Factory and sysupgrade {name} contents differ")
print("Verified ZX7981PM metadata, UBI geometry, matching kernel and root filesystem")
PY
compare_root_file() {
    unsquashfs -cat "$work/root.squashfs" "$1" > "$work/extracted"
    cmp "$work/extracted" "$2/$1"
}
for file in modem_dial.sh modem_scan.sh; do
    compare_root_file "usr/share/qmodem/$file" feeds_patches/qmodem/qmodem/files
done
compare_root_file etc/uci-defaults/99_zx7981pm_qmodem target/linux/mediatek/filogic/base-files
for file in etc/apk/keys/passwall.pub etc/apk/repositories.d/passwall2.list; do
    compare_root_file "$file" .github/zx7981pm
done
unsquashfs -cat "$work/root.squashfs" etc/apk/repositories.d/distfeeds.list > "$work/distfeeds.list"
grep -Fq '/releases/25.12.' "$work/distfeeds.list"
if grep -Fq '/qmodem/packages.adb' "$work/distfeeds.list"; then exit 1; fi
compare_root_file usr/share/passwall2/0_default_config package/zx-passwall2/luci-app-passwall2/root
for pkg in xray-core geoview chinadns-ng; do
    bin=${pkg%-core}
    unsquashfs -cat "$work/root.squashfs" "usr/bin/$bin" > "$work/$bin"
    cmp "$work/$bin" "package/zx-passwall2/$pkg/files/$bin"
done
for name in geoip geosite; do
    unsquashfs -cat "$work/root.squashfs" "usr/share/v2ray/$name.dat" > "$work/$name"
    cmp "$work/$name" dl/"$name".dat.20*
done
for pkg in luci-app-passwall2 xray-core tcping geoview chinadns-ng v2ray-geoip v2ray-geosite; do
    grep -hE "^$pkg[[:space:]]" "${manifest[@]}"
done
mkdir -p artifacts
cp "${inputs[@]}" artifacts/
cp "$work/meta.json" artifacts/sysupgrade.meta.json
(cd artifacts && sha256sum *.bin *.manifest *.buildinfo sysupgrade.meta.json > sha256sums.txt && sha256sum -c sha256sums.txt)
