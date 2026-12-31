# Grabwell Bootable USB

**Make bootable USB drives on your Mac, free.** Write Linux and other ISOs and disk images, make Windows 10 and 11
installer sticks (even when install.wim is over 4 GB), make macOS installer drives, and build multi-boot drives
that hold many ISOs and offer a menu at startup.

It only ever writes to the USB drives and SD cards you choose: internal disks, the startup disk and Time Machine
disks are never listed, and every write asks first, naming the drive.

Free and open source (MIT). macOS 14 Sonoma or later.

## What it does

| | |
| --- | --- |
| **Write images** | ISO, IMG and raw disk images, also compressed (.gz, .bz2, .xz, .zst, .zip) or as Apple disk images and VHD/VHDX files, written byte for byte and read back to check. Hybrid ISOs start both UEFI and older PCs; plain ISOs can be copied as files to a FAT32 drive for UEFI computers. Write the same image to several drives at once. |
| **Windows installers** | Choose a Windows 10 or 11 ISO and the app makes a FAT32 installer stick that starts any UEFI PC. An install.wim over 4 GB is split into parts the way Microsoft documents, straight onto the drive. Shows the editions in the image. |
| **Windows setup options** | Optional answers for Windows Setup: skip the TPM, Secure Boot and RAM checks on Windows 11, create a local account, set region and keyboard, turn off the privacy questions. Options that don't apply to the chosen image are greyed out with the reason. |
| **macOS installers** | Turn an "Install macOS" app into a bootable installer drive with Apple's own tool, or list the full installers Apple offers this Mac and download one. |
| **Multi-boot drives** | Put many ISO, WIM, IMG, VHD and EFI files on one drive and pick one from a menu when the computer starts. The app downloads the free Ventoy boot loader from its official releases when you ask, checks it, installs and updates it, copies images onto the drive and edits the boot menu settings. |
| **Drive tools** | Format (exFAT, FAT32 also over 32 GB, FAT, Mac OS Extended, APFS, UDF, in up to four partitions), restore a used boot drive to normal use, zero a drive, check a stick's real capacity (catches fake sticks), save a drive to an image file (.img, .iso, .dmg, .vhd, .vhdx), write it back, and clone one drive to others. |
| **Checks** | MD5, SHA-1, SHA-256 and SHA-512 of any image, with a box to paste the checksum from the download page. A download that stopped early is spotted. Every write is read back and compared. |
| **Open from the web** | Paste a download link and the image is downloaded, then opened. |
| **Safe by design** | Only removable drives and SD cards are listed by default (external hard drives on request). The drive is checked again right before writing, so a stick swapped meanwhile is never written. Cancel is always the default answer. |

## Install

1. Download `Grabwell-Bootable-USB-<version>.dmg` from the Releases page, open it and drag **Grabwell Bootable USB**
   to Applications.
2. The app is free and isn't signed with a paid Apple Developer ID, so the first time macOS says it can't check it.
   Open it once, then go to **System Settings › Privacy & Security** and click **Open Anyway**. Or, in Terminal:

   ```sh
   xattr -dr com.apple.quarantine "/Applications/Grabwell Bootable USB.app"
   ```

`SHA256SUMS.txt` next to each release lets you check the download.

To uninstall, quit the app and drag it to the Bin.

## Using it

1. **Image:** choose an ISO or disk image, drop one on the window, paste a web address, or pick a macOS installer.
2. **Drive:** pick the USB drive or SD card (or several, for writing the same image to many).
3. **Write:** confirm the question that names the drive, and type your Mac password when macOS asks.

When it's done, start the PC from the drive with its boot-menu key (often F12, F11, F10 or Esc), or hold Option (⌥)
at startup on an Intel Mac. Macs with Apple silicon can start macOS installers, but not Windows or Linux, from a USB
drive.

## Permissions, and why

| Permission | Why |
| --- | --- |
| Administrator password | Writing every byte of a drive needs it. macOS asks once per write, in its own window; the app never sees or keeps the password. Copying files to a drive (Windows installers, UEFI copies) and a quick format don't need it. |
| Removable volumes | macOS may ask the first time the app reads a USB drive or SD card. |
| Notifications | To tell you when a long write finishes while the app is in the background. You can turn this off in Settings. |

## Privacy

Everything stays on your Mac: no accounts, no analytics, no error reports sent.

The app goes online only when you ask it to: a web address you paste, the multi-boot boot loader you download,
the list of macOS installers you ask Apple for, and a check of GitHub for new versions, which you can turn off in
Settings. Nothing about you or your drives is sent.

## Licence

MIT, © 2026 Grabwell Utilities, for our own code. See [LICENSE](LICENSE). The code by others that the app includes
is listed with its licences in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md). The multi-boot boot loader, Ventoy,
is free software under the GNU GPL version 3 or later. It isn't part of the app: it is downloaded from Ventoy's
official releases only when you ask for it. The changes in each version are in [CHANGELOG.md](CHANGELOG.md).
