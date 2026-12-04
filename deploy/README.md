# deploy/ — deploy ZeroSnap from a PC

Two independent paths:

| Path | Hosts | Touches ext4? | Needs a compiler on the PC? | Pi work |
|---|---|---|---|---|
| **FAT first-boot** (`deploy.ps1`, `deploy-fat.sh`) | Windows, Linux | No | No (prebuilt ARMv6 binaries are bundled) | Installs automatically on the next boot, then reboots |
| **Direct ext4** (`deploy.sh`) | Linux | Yes | `clang` + `lld` (or `qemu-user-static`) | Nothing; the card is ready immediately |

Both require a card already flashed with **Raspberry Pi OS Bookworm 32-bit
"with desktop"** (not Lite — Lite has no LXDE/LightDM for 退出到桌面).

---

## Windows: FAT first-boot (no WSL, no ext4 driver)

Windows cannot read ext4. This path only writes the FAT `bootfs` volume, which
Windows handles natively.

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

On the next boot the Pi:

1. boots only into `kernel-command-line.target`;
2. runs `deploy/firstboot.sh` as root;
3. installs ZeroSnap with `ZEROSNAP_PREBUILT=1` (no network, no gcc);
4. removes the hook from `cmdline.txt`, writes `zerosnap-firstboot.status`;
5. reboots into the normal system (camera).

Install log: `E:\zerosnap-firstboot.log`. Re-running the deployer resets the
one-shot markers and keeps the old log as `zerosnap-firstboot.log.prev`.

**Note:** Windows may offer to format the ext4 partition ("you need to format
this disk"). Cancel that prompt. Only the `bootfs` volume is used.

---

## Linux

### FAT first-boot (same mechanism as Windows)

```bash
sudo bash deploy/deploy-fat.sh
sudo bash deploy/deploy-fat.sh --boot /mnt/cardboot
sudo bash deploy/deploy-fat.sh --disk /dev/sdX
```

No compiler needed: `deploy/prebuilt/*` contains the ARMv6 binaries.

### Direct ext4 deploy (fastest, card ready immediately)

```bash
sudo apt install -y clang lld rsync python3
sudo bash deploy/deploy.sh
sudo bash deploy/deploy.sh --disk /dev/sdX
sudo bash deploy/deploy.sh --disk /dev/sdX --image raspios.img.xz
```

`deploy.sh` mounts both partitions, cross-compiles with `clang` + `lld`, runs
`install/install.sh`, sets LightDM autologin for the first normal user and
unmounts. Without `clang`/`lld` it falls back to `qemu-user-static` and the
card's gcc.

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
- **First boot seems stuck**: the Pi is compiling/installing. Give it 3 minutes.
  If it still does not reboot, read `zerosnap-firstboot.log` from the card.
- **`zerosnap-firstboot.status` says failed**: the log has the exact error.
  Fix the cause and re-run the deployer; it resets the one-shot markers.
- **Lite image**: the camera works, but 退出到桌面 cannot; use the desktop
  image.
