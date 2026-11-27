#!/usr/bin/env python3
"""
Generate a 1.44MB FAT12 floppy image containing EFI\BOOT\BOOTX64.EFI.
The image can be mounted as a floppy in VMware; UEFI firmware will see it
as a FAT filesystem (fs0:) and can execute the kernel from it.
"""
import struct
import sys
import os

SECTOR = 512
TOTAL_SECTORS = 2880          # 1.44MB floppy
FAT_SECTORS = 9
FAT_START = 1
FAT2_START = FAT_START + FAT_SECTORS
ROOT_START = FAT2_START + FAT_SECTORS
ROOT_ENTRIES = 224
ROOT_SECTORS = (ROOT_ENTRIES * 32) // SECTOR
DATA_START = ROOT_START + ROOT_SECTORS
TOTAL_CLUSTERS = TOTAL_SECTORS - DATA_START

image = bytearray(SECTOR * TOTAL_SECTORS)
fat = bytearray(SECTOR * FAT_SECTORS)

def set_fat_entry(n, value):
    """Set a 12-bit FAT entry."""
    if n % 2 == 0:
        off = n * 3 // 2
        fat[off] = value & 0xFF
        fat[off + 1] = (fat[off + 1] & 0xF0) | ((value >> 8) & 0x0F)
    else:
        off = n * 3 // 2
        fat[off] = (fat[off] & 0x0F) | ((value & 0x0F) << 4)
        fat[off + 1] = (value >> 4) & 0xFF

def cluster_to_offset(cluster):
    return (DATA_START + (cluster - 2)) * SECTOR

# FAT reserved entries
set_fat_entry(0, 0xFF0)
set_fat_entry(1, 0xFFF)

# Allocate clusters: 2 = EFI dir, 3 = BOOT dir, 4..N = kernel data
kernel_path = os.path.join(os.path.dirname(__file__), 'build', 'BOOTX64.EFI')
with open(kernel_path, 'rb') as f:
    kernel = f.read()

clusters_needed = (len(kernel) + SECTOR - 1) // SECTOR
kernel_start_cluster = 4

for i in range(clusters_needed):
    cluster = kernel_start_cluster + i
    next_val = kernel_start_cluster + i + 1 if i < clusters_needed - 1 else 0xFFF
    set_fat_entry(cluster, next_val)
    chunk = kernel[i * SECTOR:(i + 1) * SECTOR]
    image[cluster_to_offset(cluster):cluster_to_offset(cluster) + len(chunk)] = chunk

set_fat_entry(2, 0xFFF)   # EFI dir
set_fat_entry(3, 0xFFF)   # BOOT dir

def make_dir_entry(name, is_dir, cluster, size):
    """Create a FAT12 short directory entry (32 bytes)."""
    e = bytearray(32)
    if is_dir:
        name8 = name.ljust(8)[:8]
        name3 = '   '
    else:
        base, ext = os.path.splitext(name)
        name8 = base.ljust(8)[:8]
        name3 = ext.lstrip('.').ljust(3)[:3]
    e[0:8] = name8.encode('ascii')
    e[8:11] = name3.encode('ascii')
    e[11] = 0x10 if is_dir else 0x20
    e[26:28] = struct.pack('<H', cluster)
    e[28:32] = struct.pack('<I', size)
    return e

# EFI directory (cluster 2): "." ".." and BOOT
efi_dir = bytearray()
efi_dir += make_dir_entry('.', True, 2, 0)
efi_dir += make_dir_entry('..', True, 0, 0)
efi_dir += make_dir_entry('BOOT', True, 3, 0)
image[cluster_to_offset(2):cluster_to_offset(2) + len(efi_dir)] = efi_dir

# BOOT directory (cluster 3): "." ".." and BOOTX64.EFI
boot_dir = bytearray()
boot_dir += make_dir_entry('.', True, 3, 0)
boot_dir += make_dir_entry('..', True, 0, 0)
boot_dir += make_dir_entry('BOOTX64.EFI', False, kernel_start_cluster, len(kernel))
image[cluster_to_offset(3):cluster_to_offset(3) + len(boot_dir)] = boot_dir

# Root directory: EFI entry
root = bytearray()
root += make_dir_entry('EFI', True, 2, 0)
root_off = ROOT_START * SECTOR
image[root_off:root_off + len(root)] = root

# Boot sector BPB
bs = bytearray(SECTOR)
bs[0:3] = b'\xEB\x3C\x90'                    # jump
bs[3:11] = b'MINIOS  '                        # OEM name
bs[11:13] = struct.pack('<H', SECTOR)         # bytes/sector
bs[13] = 1                                    # sectors/cluster
bs[14:16] = struct.pack('<H', 1)                # reserved sectors (boot sector only)
bs[16] = 2                                    # number of FATs
bs[17:19] = struct.pack('<H', ROOT_ENTRIES)   # root entries
bs[19:21] = struct.pack('<H', TOTAL_SECTORS)  # total sectors 16-bit
bs[21] = 0xF0                                 # media descriptor
bs[22:24] = struct.pack('<H', FAT_SECTORS)    # sectors/FAT
bs[24:26] = struct.pack('<H', 18)             # sectors/track
bs[26:28] = struct.pack('<H', 2)              # heads
bs[28:32] = struct.pack('<I', 0)              # hidden sectors
bs[510:512] = b'\x55\xAA'                     # signature
image[0:SECTOR] = bs

# Copy FATs into image
fat_off = FAT_START * SECTOR
image[fat_off:fat_off + len(fat)] = fat
fat2_off = FAT2_START * SECTOR
image[fat2_off:fat2_off + len(fat)] = fat

# Write image
out = os.path.join(os.path.dirname(__file__), 'MiniOS.flp')
with open(out, 'wb') as f:
    f.write(image)

print(f"Created {out}")
print(f"  Size: {len(image)} bytes")
print(f"  Kernel: {len(kernel)} bytes in {clusters_needed} clusters")
