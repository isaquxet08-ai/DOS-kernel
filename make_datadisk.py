#!/usr/bin/env python3
"""Build a 64 MB FAT16 disk image with an MBR partition table.

Many UEFI firmware implementations refuse to expose a raw ("superfloppy")
FAT volume - they only enumerate partitions listed in a partition table.
So the FAT16 volume lives inside partition 1, starting at LBA 2048.

    sector 0        MBR, one partition of type 0x0E (FAT16 LBA)
    sector 2048     FAT16 boot sector, 2 FATs, root dir, data area
"""

import struct
import sys

TOTAL_SECTORS = 131072          # 64 MiB disk
PART_START = 2048               # 1 MiB alignment
VOL_SECTORS = TOTAL_SECTORS - PART_START

BPS = 512
SPC = 4                         # 2 KiB clusters
RESERVED = 1
NFATS = 2
ROOT_ENTRIES = 512
FAT_SECTORS = 128
ROOT_SECTORS = ROOT_ENTRIES * 32 // BPS                      # 32
DATA_START = RESERVED + NFATS * FAT_SECTORS + ROOT_SECTORS   # 289
CLUSTER_BYTES = SPC * BPS
VOL_OFF = PART_START * BPS


def real(text: str) -> bytes:
    return text.replace("\n", "\r\n").encode("ascii")


def pad_cluster(data: bytes) -> bytes:
    if len(data) % CLUSTER_BYTES:
        data += b"\x00" * (CLUSTER_BYTES - len(data) % CLUSTER_BYTES)
    return data


MINIOS_SYS = real("MINIOS DATA DISK\n")
README = real(
    "MiniOS data disk - 63 MB of FAT16 on a 64 MB disk\n"
    "=================================================\n"
    "This volume is drive C: in MiniOS.\n"
    "\n"
    "Things to try:\n"
    "  DIR\n"
    "  EDIT HELLO.TXT\n"
    "  TYPE HELLO.TXT\n"
    "  CD DOCS\n"
    "  TYPE WELCOME.TXT\n"
    "\n"
    "Files written here survive a reboot: the kernel asks the UEFI\n"
    "firmware to persist them into minios-data-flat.vmdk on the host.\n"
)
WELCOME = real(
    "Welcome to DOCS\\\n"
    "---------------\n"
    "You are browsing a real FAT16 volume that lives on a\n"
    "64 MB virtual hard disk, not on the 1.44 MB floppy.\n"
    "\n"
    "Try: EDIT BIG.TXT  and then TYPE BIG.TXT\n"
)

img = bytearray(TOTAL_SECTORS * BPS)

# ---------- MBR ----------
mbr = bytearray(BPS)
mbr[446] = 0x80                          # active flag
mbr[447:450] = b"\xFE\xFF\xFF"           # CHS start (out of range -> use LBA)
mbr[450] = 0x0E                          # type: FAT16 LBA
mbr[451:454] = b"\xFE\xFF\xFF"           # CHS end
struct.pack_into("<I", mbr, 454, PART_START)
struct.pack_into("<I", mbr, 458, VOL_SECTORS)
mbr[510:512] = b"\x55\xAA"
img[0:BPS] = mbr

# ---------- FAT16 boot sector (inside partition) ----------
bs = bytearray(BPS)
bs[0:3] = b"\xEB\x3C\x90"
bs[3:11] = b"MINIOS  "
struct.pack_into("<H", bs, 11, BPS)
bs[13] = SPC
struct.pack_into("<H", bs, 14, RESERVED)
bs[16] = NFATS
struct.pack_into("<H", bs, 17, ROOT_ENTRIES)
struct.pack_into("<H", bs, 19, 0)                 # 16-bit count unused
bs[21] = 0xF8
struct.pack_into("<H", bs, 22, FAT_SECTORS)
struct.pack_into("<H", bs, 24, 32)                # sectors per track
struct.pack_into("<H", bs, 26, 64)                # heads
struct.pack_into("<I", bs, 28, PART_START)        # hidden sectors
struct.pack_into("<I", bs, 32, VOL_SECTORS)       # 32-bit sector count
bs[36] = 0x80
bs[38] = 0x29
struct.pack_into("<I", bs, 39, 0x12345678)
bs[43:54] = b"MINIOSDATA "
bs[54:62] = b"FAT16   "
bs[62:64] = b"\x55\xAA"
img[VOL_OFF:VOL_OFF + BPS] = bs

# ---------- FAT (two copies) ----------
fat = bytearray(FAT_SECTORS * BPS)
struct.pack_into("<H", fat, 0, 0xFFF8)
struct.pack_into("<H", fat, 2, 0xFFFF)
for cluster in (2, 3, 4, 5):
    struct.pack_into("<H", fat, cluster * 2, 0xFFFF)
fat1 = VOL_OFF + RESERVED * BPS
img[fat1:fat1 + len(fat)] = fat
img[fat1 + len(fat):fat1 + 2 * len(fat)] = fat

ROOT_START = VOL_OFF + (RESERVED + NFATS * FAT_SECTORS) * BPS


def dirent(name: bytes, attr: int, cluster: int, size: int) -> bytes:
    entry = bytearray(32)
    base, _, ext = name.partition(b".")
    entry[0:8] = base.ljust(8)[:8]
    entry[8:11] = ext.ljust(3)[:3]
    entry[11] = attr
    struct.pack_into("<H", entry, 20, cluster >> 16)
    struct.pack_into("<H", entry, 26, cluster & 0xFFFF)
    struct.pack_into("<I", entry, 28, size)
    return bytes(entry)


root = b""
root += dirent(b"MINIOS.SYS", 0x20, 2, len(MINIOS_SYS))
root += dirent(b"README.TXT", 0x20, 3, len(README))
root += dirent(b"DOCS", 0x10, 4, 0)
img[ROOT_START:ROOT_START + len(root)] = root


def cluster_offset(cluster: int) -> int:
    return VOL_OFF + (DATA_START + (cluster - 2) * SPC) * BPS


docs = b""
docs += dirent(b".", 0x10, 4, 0)
docs += dirent(b"..", 0x10, 0, 0)
docs += dirent(b"WELCOME.TXT", 0x20, 5, len(WELCOME))
off = cluster_offset(4)
img[off:off + len(docs)] = docs

for cluster, data in ((2, MINIOS_SYS), (3, README), (5, WELCOME)):
    off = cluster_offset(cluster)
    padded = pad_cluster(data)
    img[off:off + len(padded)] = padded

clusters = (VOL_SECTORS - DATA_START) // SPC
out = sys.argv[1] if len(sys.argv) > 1 else "minios-data.img"
with open(out, "wb") as f:
    f.write(img)
print(f"Created {out} ({len(img)} bytes, {len(img) // 1024 // 1024} MiB)")
print(f"  MBR: partition 1 type=0x0E at LBA {PART_START}, {VOL_SECTORS} sectors")
print(f"  FAT16: data starts at volume sector {DATA_START}, {clusters} clusters x {CLUSTER_BYTES} B")
