# deploy/ — one-command PC-side deployment

Deploy ZeroSnap onto an SD card that already has **Raspberry Pi OS Bookworm
32-bit (with desktop)** written to it. Nothing runs on the Pi.

## Linux

```bash
sudo apt install -y clang lld rsync python3
sudo bash deploy/deploy.sh
```

Useful options:

```bash
sudo bash deploy/deploy.sh --disk /dev/sdX          # pick the card explicitly
sudo bash deploy/deploy.sh --disk /dev/sdX --image raspios.img.xz   # flash first
```

The script finds the `bootfs` / `rootfs` partitions, refuses to touch the disk
that hosts the running system, mounts the card, cross-compiles the ARMv6 UI
with `clang` + `lld`, runs `install/install.sh`, configures LightDM autologin
for the first normal user, syncs and unmounts.

If `clang` / `lld` are missing it falls back to `qemu-user-static` + the card's
own gcc. Without either it stops with an apt command to run.

## Windows

Windows cannot read the ext4 root partition, so the PowerShell launcher uses
WSL2.

One-time setup:

```powershell
wsl --install -d Ubuntu
```

Then, from the repository root:

```powershell
powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1
```

Options:

```powershell
powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1 -DiskNumber 2
powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1 -DiskNumber 2 -Image .\raspios.img.xz
```

The launcher:

1. elevates itself (administrator is required for `wsl --mount`);
2. finds the disk whose FAT partition is labelled `bootfs`;
3. attaches the card to WSL2;
4. installs `clang lld rsync python3` inside WSL on first use;
5. copies the repository into WSL and runs `deploy/deploy.sh`;
6. unmounts the card.

Use `-SkipDeps` if the WSL distro already has the build tools or has no network.

## Requirements and notes

- The card must be **Bookworm 32-bit with desktop**, not Lite. A Lite image can
  run the camera but has no LXDE/LightDM for **退出到桌面**.
- Autologin is configured automatically: the first user with a `/home`
  directory and uid ≥ 1000 is set as `autologin-user`.
- The installer writes the `tft9341` overlay, `gpu_mem=128`, the ARMv6 UI,
  systemd units, the `zerosnap-desktop` session wrapper and the core-dump
  config. It does not touch photos.
- If `wsl --mount` fails, run `wsl --update`, close Explorer windows pointing at
  the card, or take the disk offline first:
  `Get-Disk -Number N | Set-Disk -IsOffline $true`.
- `--image` / `-Image` needs Raspberry Pi Imager with `--cli` support and the
  whole-disk path; it erases the card.
