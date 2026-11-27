#!/usr/bin/env python3
"""
Build a FAT12 floppy image containing the kernel at EFI\BOOT\BOOTX64.EFI
and all compiled .com programs under BIN\.
"""
import struct
import os

SECTOR = 512
TOTAL_SECTORS = 2880          # 1.44MB
FAT_SECTORS = 9
FAT_START = 1
FAT2_START = FAT_START + FAT_SECTORS
ROOT_START = FAT2_START + FAT_SECTORS
ROOT_ENTRIES = 224
ROOT_SECTORS = (ROOT_ENTRIES * 32) // SECTOR
DATA_START = ROOT_START + ROOT_SECTORS

HERE = os.path.dirname(os.path.abspath(__file__))
image = bytearray(SECTOR * TOTAL_SECTORS)
fat = bytearray(SECTOR * FAT_SECTORS)

def set_fat(n, value):
    if n % 2 == 0:
        off = n * 3 // 2
        fat[off] = value & 0xFF
        fat[off + 1] = (fat[off + 1] & 0xF0) | ((value >> 8) & 0x0F)
    else:
        off = n * 3 // 2
        fat[off] = (fat[off] & 0x0F) | ((value & 0x0F) << 4)
        fat[off + 1] = (value >> 4) & 0xFF

def cluster_off(c):
    return (DATA_START + (c - 2)) * SECTOR

set_fat(0, 0xFF0)
set_fat(1, 0xFFF)

next_cluster = 2

def alloc_chain(data):
    global next_cluster
    need = max(1, (len(data) + SECTOR - 1) // SECTOR)
    first = next_cluster
    for i in range(need):
        c = next_cluster
        nxt = first + i + 1 if i < need - 1 else 0xFFF
        set_fat(c, nxt)
        chunk = data[i * SECTOR:(i + 1) * SECTOR]
        image[cluster_off(c):cluster_off(c) + len(chunk)] = chunk
        next_cluster += 1
    return first

def dirent(name, is_dir, cluster, size):
    e = bytearray(32)
    if is_dir:
        e[0:8] = name.ljust(8)[:8].encode('ascii')
        e[8:11] = b'   '
    else:
        base, ext = os.path.splitext(name)
        e[0:8] = base.ljust(8)[:8].encode('ascii')
        e[8:11] = ext.lstrip('.').ljust(3)[:3].encode('ascii')
    e[11] = 0x10 if is_dir else 0x20
    e[26:28] = struct.pack('<H', cluster)
    e[28:32] = struct.pack('<I', size)
    return e

# Collect files: kernel + all apps
files = []  # (fat_name, path)
kernel = os.path.join(HERE, 'build', 'BOOTX64.EFI')
if os.path.exists(kernel):
    files.append(('BOOTX64.EFI', kernel, None))

apps_dir = os.path.join(HERE, 'apps')
app_files = []
if os.path.isdir(apps_dir):
    for f in sorted(os.listdir(apps_dir)):
        if f.upper().endswith('.COM') or f.upper().endswith('.EXE'):
            app_files.append((f, os.path.join(apps_dir, f)))

# Layout: cluster 2 = EFI dir, 3 = BOOT dir, 4 = BIN dir
efi_c, boot_c, bin_c = 2, 3, 4
set_fat(efi_c, 0xFFF)
set_fat(boot_c, 0xFFF)
set_fat(bin_c, 0xFFF)
next_cluster = 5

# Kernel goes in EFI\BOOT
with open(kernel, 'rb') as f:
    kdata = f.read()
kc = alloc_chain(kdata)

# Apps go in BIN
app_entries = []
for name, path in app_files:
    with open(path, 'rb') as f:
        adata = f.read()
    ac = alloc_chain(adata)
    app_entries.append((name, ac, len(adata)))

# EFI dir
d = bytearray()
d += dirent('.', True, efi_c, 0)
d += dirent('..', True, 0, 0)
d += dirent('BOOT', True, boot_c, 0)
image[cluster_off(efi_c):cluster_off(efi_c) + len(d)] = d

# BOOT dir
d = bytearray()
d += dirent('.', True, boot_c, 0)
d += dirent('..', True, 0, 0)
d += dirent('BOOTX64.EFI', False, kc, len(kdata))
image[cluster_off(boot_c):cluster_off(boot_c) + len(d)] = d

# BIN dir
d = bytearray()
d += dirent('.', True, bin_c, 0)
d += dirent('..', True, 0, 0)
for name, c, size in app_entries:
    d += dirent(name, False, c, size)
image[cluster_off(bin_c):cluster_off(bin_c) + len(d)] = d

# Root
root = bytearray()
root += dirent('EFI', True, efi_c, 0)
root += dirent('BIN', True, bin_c, 0)
root_off = ROOT_START * SECTOR
image[root_off:root_off + len(root)] = root

# Boot sector
bs = bytearray(SECTOR)
bs[0:3] = b'\xEB\x3C\x90'
bs[3:11] = b'MINIOS  '
bs[11:13] = struct.pack('<H', SECTOR)
bs[13] = 1
bs[14:16] = struct.pack('<H', 1)
bs[16] = 2
bs[17:19] = struct.pack('<H', ROOT_ENTRIES)
bs[19:21] = struct.pack('<H', TOTAL_SECTORS)
bs[21] = 0xF0
bs[22:24] = struct.pack('<H', FAT_SECTORS)
bs[24:26] = struct.pack('<H', 18)
bs[26:28] = struct.pack('<H', 2)
bs[28:32] = struct.pack('<I', 0)
bs[510:512] = b'\x55\xAA'
image[0:SECTOR] = bs

image[FAT_START * SECTOR:FAT_START * SECTOR + len(fat)] = fat
image[FAT2_START * SECTOR:FAT2_START * SECTOR + len(fat)] = fat

out = os.path.join(HERE, 'MiniOS.flp')
with open(out, 'wb') as f:
    f.write(image)

print(f"Created {out} ({len(image)} bytes)")
print(f"  Kernel: {len(kdata)} bytes")
for name, c, size in app_entries:
    print(f"  BIN\\{name}: {size} bytes (cluster {c})")
