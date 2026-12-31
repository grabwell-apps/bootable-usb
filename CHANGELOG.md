# Changelog

## 0.1.0 (31 Dec 2026)

First version.

- **Write images** byte for byte (ISO, IMG, compressed .gz/.bz2/.xz/.zst/.zip, Apple disk images, VHD/VHDX) and read
  them back to check; copy plain ISOs as files for UEFI computers; write to several drives at once.
- **Windows 10 and 11 installer sticks** on FAT32, with install.wim over 4 GB split into parts, and optional Windows
  Setup answers (skip the Windows 11 hardware checks, local account, region, privacy questions).
- **macOS installer drives** from an "Install macOS" app, and the list of full installers Apple offers.
- **Multi-boot drives** with the Ventoy boot loader, downloaded and checked only when you ask: install, update,
  reformat, copy images and edit the boot menu settings.
- **Drive tools**: format, restore to normal use, zero, check real capacity, save to an image file, write it back,
  clone.
- **Checksums** (MD5, SHA-1, SHA-256, SHA-512) with paste-to-compare; downloads that stopped early are spotted.
- **Safety**: only removable drives and SD cards are listed by default, internal and startup disks never; the drive
  is checked again right before writing; every write asks first and names the drive.
