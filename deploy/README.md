# deploy/ — deploy ZeroSnap from a PC

Two independent paths:

| Path | Hosts | Touches ext4? | Needs a compiler on the PC? | Pi work |
|---|---|---|---|---|
| **FAT first-boot** (`deploy.ps1`, `deploy-fat.sh`) | Windows, Linux | No | No (prebuilt ARMv6 binaries are bundled) | Installs automatically and creates the photo partition over two boots |
| **Direct ext4** (`deploy.sh`) | Linux | Yes | `clang` + `lld` (or `qemu-user-static`) | Nothing; the card is ready immediately |

Both require a card already flashed with **Raspberry Pi OS Bookworm 32-bit
"with desktop"** (not Lite — Lite has no LXDE/LightDM for 退出到桌面).

---

## Storage layout

On a fresh card ZeroSnap keeps the 512 MB boot partition (`p1`, label `bootfs`)
untouched and splits the remaining space about 50/50:

| Partition | Filesystem | Label | Mounted at | Contents |
|---|---|---|---|---|
| `p1` | FAT32 | `bootfs` | `/boot/firmware` | firmware, kernel, config |
| `p2` | ext4 | `rootfs` | `/` | Raspberry Pi OS + `/opt/zerosnap` |
| `p3` | FAT32 | `zerosnap` | `/boot/firmware/Camera` | photos and `.preview` thumbnails |

- Rootfs keeps at least the larger of `used space + 2 GiB` and
  `resize2fs minimum + 256 MiB`; photos get at least ~1 GiB. Partitions are
  aligned to 1 MiB.
- On a card that is too small to satisfy those margins (some 8 GB cards with
  a full desktop image), nothing is repartitioned: the installer logs a warning
  and keeps photos on bootfs in `/boot/firmware/Camera` as before.
- On reinstall/upgrade an existing `p3` or an existing fstab entry for
  `/boot/firmware/Camera` is kept, and an existing FAT32 `p3` is never
  reformatted. Existing photos are preserved.
- App paths do not change: the daemon, UI and gallery still use
  `/boot/firmware/Camera`. On a PC, the photos are on the `zerosnap` volume,
  which Windows, macOS and Linux all read natively. On the bootfs-only fallback
  they remain in the `Camera` folder inside `bootfs`.

---

## Windows: FAT first-boot (no WSL, no ext4 driver)

Windows cannot read ext4. This path only writes the FAT `bootfs` volume, which
Windows handles natively. The Pi performs the offline rootfs resize and creates
the FAT32 photo partition on its first boot.

```powershell
git clone https://github.com/hellohub1212/zerosnap.git
cd zerosnap
powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1
```

Useful options:

```powershell
powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1 -BootDrive E
powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1 -Yes
```

What it does:

1. finds the volume labelled `bootfs` (or uses `-BootDrive`);
2. copies the repository to `E:\zerosnap-deploy`;
3. appends to `cmdline.txt`:

   ```
   systemd.run=/boot/firmware/zerosnap-deploy/deploy/firstboot.sh
   systemd.run_success_action=reboot
   systemd.run_failure_action=reboot
   systemd.unit=kernel-command-line.target
   ```

4. flushes the volume.

On the Pi's first boot:

1. it boots only into `kernel-command-line.target`;
2. runs `deploy/firstboot.sh` as root;
3. installs ZeroSnap with `ZEROSNAP_PREBUILT=1` (no network, no gcc);
4. installs a one-shot initramfs hook, rebuilds the initramfs, adds
   `zerosnap.photo=1` to `cmdline.txt` and sets `auto_initramfs=1`;
5. removes the first-boot hook, writes `zerosnap-firstboot.status`, and
   reboots.

On the second boot, before the root filesystem is mounted, the initramfs hook
shrinks/grows `p2` offline (`e2fsck` + `resize2fs`) and creates `p3`. After
root mounts, `zerosnap-photo-setup.service` formats `p3` FAT32 (label
`zerosnap`), moves existing photos from bootfs `/boot/firmware/Camera` (with
verification), mounts `p3` at that path, adds the PARTUUID entry to `/etc/fstab`,
clears `zerosnap.photo=1` and restores `auto_initramfs=0`. The camera starts
after that. **No interaction on the board is needed.**

Install log: `E:\zerosnap-firstboot.log`. Photo setup result and log:
`zerosnap-photo.status` and `zerosnap-photo-setup.log` in the card root.
Re-running the deployer resets the one-shot markers and keeps the old install
log as `zerosnap-firstboot.log.prev`.

If the card is too small, or the initramfs cannot be built/verified, the
installer falls back to the bootfs-only layout: existing photos stay on bootfs
and the system boots normally. After the Pi has booted, plugging the card into
Windows/macOS/Linux shows the `bootfs` and `zerosnap` FAT32 volumes.

**Note:** Windows may offer to format the ext4 partition ("you need to format
this disk") or show the Linux partitions as unknown before the Pi has created
`p3`. Cancel that prompt. Only the `bootfs` volume is written from Windows.

---

## Linux

### FAT first-boot (same mechanism as Windows)

```bash
sudo bash deploy/deploy-fat.sh
sudo bash deploy/deploy-fat.sh --boot /mnt/cardboot
sudo bash deploy/deploy-fat.sh --disk /dev/sdX
```

No compiler needed: `deploy/prebuilt/*` contains the ARMv6 binaries. The Pi
installs and repartitions automatically over the next two boots, exactly like
the Windows path above.

### Direct ext4 deploy (fastest, card ready immediately)

```bash
sudo apt install -y clang lld rsync python3 e2fsprogs util-linux dosfstools
sudo bash deploy/deploy.sh
sudo bash deploy/deploy.sh --disk /dev/sdX
sudo bash deploy/deploy.sh --disk /dev/sdX --image raspios.img.xz
```

`deploy.sh` unmounts the card, resizes `p2` offline with `e2fsck` +
`resize2fs` and creates `p3` (`photo-repartition.sh`), then mounts both
partitions, cross-compiles with `clang` + `lld`, runs `install/install.sh`,
migrates any bootfs photos to `p3`, writes the fstab entry, sets LightDM
autologin for the first normal user and unmounts. Without `clang`/`lld` it
falls back to `qemu-user-static` and the card's gcc. Without `dosfstools`
(`mkfs.fat`) it only creates the empty `p3`; the Pi formats and migrates it on
the first boot via `zerosnap-photo-setup.service` (still no extra reboot).

---

## Prebuilt ARMv6 binaries

`deploy/prebuilt/` holds `zerosnap-ui`, `zerosnap-bench` and `libyuv420.so`.
`install.sh` uses them when `ZEROSNAP_PREBUILT=1`, so the first-boot installer
never needs a compiler or network.

Regenerate them after changing `native/src` or `app/backend/native/yuv420.c`:

```bash
sudo bash deploy/build-prebuilt.sh --sysroot /mnt/card
```

`--sysroot` is a mounted Raspberry Pi OS root (use the card itself so the
binaries match its libc). Requires `clang` and `ld.lld`.

---

## Troubleshooting

- **`bootfs` has no drive letter on Windows**: assign one in Disk Management
  (or `mountvol`), then rerun with `-BootDrive`.
- **First boot seems stuck**: the Pi is installing and then repartitioning.
  Give it a few minutes. If it still does not reboot, read
  `zerosnap-firstboot.log` from the card.
- **`zerosnap-firstboot.status` says failed**: the log has the exact error.
  Fix the cause and re-run the deployer; it resets the one-shot markers.
- **`zerosnap-photo.status` says failed**: `zerosnap-photo-setup.log` has the
  detail. A fallback failure removes the one-shot token and leaves photos on
  bootfs, so the camera still boots. Fix the cause and re-run the deployer or
  `install/install.sh` on the Pi. A `failed (will retry)` result means the
  photos are already safe on `p3`; the next boot retries the mount/fstab step.
- **Card too small / "keeping photos on bootfs"**: the partition policy needs
  about `used rootfs + 2 GiB` plus 1 GiB for photos. Free space or use a
  16 GB+ card; the current card keeps working with photos on bootfs.
- **Lite image**: the camera works, but 退出到桌面 cannot; use the desktop
  image.
