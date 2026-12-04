# ZeroSnap: one-command Windows deployment onto an already-flashed SD card.
#
# Windows cannot read the ext4 root partition, so this launcher attaches the
# card to WSL2 (which can), copies the repository into the WSL filesystem and
# runs deploy/deploy.sh there.  Nothing runs on the Pi.
#
# Prerequisites (once):
#   1. WSL2 with a Linux distro:   wsl --install -d Ubuntu
#   2. Raspberry Pi Imager, if you also want to flash the image.
#
# Usage (from the repository root, in PowerShell):
#   powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1
#   powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1 -DiskNumber 2
#   powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1 -DiskNumber 2 `
#              -Image .\2024-11-19-raspios-bookworm-armhf.img.xz
#
# The script asks for administrator rights because "wsl --mount" needs them.

[CmdletBinding()]
param(
    [int]$DiskNumber = -1,
    [string]$Distro = "",
    [string]$Image = "",
    [switch]$Yes,
    [switch]$SkipDeps
)

$ErrorActionPreference = "Stop"

function Info([string]$Message) { Write-Host "[deploy] $Message" }
function Warn([string]$Message) { Write-Host "[deploy] 警告：$Message" -ForegroundColor Yellow }
function Fail([string]$Message) { Write-Host "[deploy] 错误：$Message" -ForegroundColor Red; exit 1 }

# Resolve the image before elevation: the elevated process starts in System32,
# so a relative path would no longer point at the same file.
if ($Image) {
    try { $Image = (Resolve-Path $Image).Path }
    catch { Fail "镜像不存在：$Image" }
}

# --- administrator rights (needed for wsl --mount) -------------------------
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Info "需要管理员权限来挂载磁盘，正在重新启动..."
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $PSCommandPath
    if ($DiskNumber -ge 0) { $argLine += " -DiskNumber $DiskNumber" }
    if ($Distro) { $argLine += (' -Distro "{0}"' -f $Distro) }
    if ($Image)  { $argLine += (' -Image "{0}"' -f $Image) }
    if ($Yes)       { $argLine += " -Yes" }
    if ($SkipDeps)  { $argLine += " -SkipDeps" }
    Start-Process -FilePath "powershell.exe" -ArgumentList $argLine -Verb RunAs -Wait
    exit $LASTEXITCODE
}

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path

# --- WSL2 ------------------------------------------------------------------
if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
    Fail "没有找到 wsl.exe。请先运行: wsl --install -d Ubuntu"
}
$wslBase = @()
if ($Distro) { $wslBase = @("-d", $Distro) }

try {
    $distros = @(
        & wsl.exe --list --quiet 2>$null |
            ForEach-Object { ($_ -replace "`0", "").Trim() } |
            Where-Object { $_ -ne "" }
    )
} catch {
    $distros = @()
}
if ($distros.Count -eq 0) {
    Fail "WSL 里没有 Linux 发行版。请运行: wsl --install -d Ubuntu"
}

# --- locate the card -------------------------------------------------------
function Get-BootfsDiskNumber {
    foreach ($volume in (Get-Volume -ErrorAction SilentlyContinue)) {
        if ($volume.FileSystemLabel -ne "bootfs") { continue }
        foreach ($part in (Get-Partition -ErrorAction SilentlyContinue)) {
            if ($part.AccessPaths -contains $volume.UniqueId) {
                return [int]$part.DiskNumber
            }
        }
        if ($volume.DriveLetter) {
            $part = Get-Partition -DriveLetter $volume.DriveLetter -ErrorAction SilentlyContinue
            if ($part) { return [int]$part.DiskNumber }
        }
    }
    return -1
}

if ($DiskNumber -lt 0) {
    $DiskNumber = Get-BootfsDiskNumber
}
if ($DiskNumber -lt 0) {
    Warn "没有自动找到带 bootfs 分区的卡。当前磁盘："
    Get-Disk | Format-Table Number, FriendlyName, @{N = "SizeGB"; E = { [math]::Round($_.Size / 1GB, 1) } }, IsBoot, IsSystem -AutoSize | Out-Host
    Fail "请重新运行并加上 -DiskNumber <上面的编号>"
}

$disk = Get-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
if (-not $disk) { Fail "磁盘 $DiskNumber 不存在" }
if ($disk.IsBoot -or $disk.IsSystem) { Fail "磁盘 $DiskNumber 是系统盘，拒绝操作" }
$partitions = @(Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue)
if ($partitions.Count -lt 2) { Fail "磁盘 $DiskNumber 看起来不像 Raspberry Pi OS 镜像（分区不足）" }

$diskPath = "\\.\PHYSICALDRIVE$DiskNumber"
$mountBase = "/mnt/wsl/PHYSICALDRIVE$DiskNumber"

Info "目标磁盘：$($disk.FriendlyName)  ($([math]::Round($disk.Size / 1GB, 1)) GB, disk $DiskNumber)"

# --- optional: flash the image first --------------------------------------
if ($Image) {
    $imager = Get-Command rpi-imager.exe -ErrorAction SilentlyContinue
    if (-not $imager) { $imager = Get-Command rpi-imager -ErrorAction SilentlyContinue }
    if (-not $imager) {
        Fail "没有找到 Raspberry Pi Imager。先安装它，或手动烧录后再不带 -Image 运行"
    }
    $help = (& $imager.Source --help 2>&1) -join "`n"
    if ($help -notmatch "--cli") {
        Fail "这个版本的 Raspberry Pi Imager 不支持 --cli，请升级"
    }
    if (-not $Yes) {
        $answer = Read-Host "[deploy] 即将把 $Image 烧录到 $diskPath，整张卡会被清空。继续? [y/N]"
        if ($answer -notmatch '^[yY]') { Fail "已取消" }
    }
    Info "正在烧录镜像..."
    & $imager.Source --cli $Image $diskPath
    if ($LASTEXITCODE -ne 0) { Fail "烧录失败（退出码 $LASTEXITCODE）" }
    Start-Sleep -Seconds 3
}

# --- mount the card inside WSL2 -------------------------------------------
Info "正在把磁盘挂载到 WSL2..."
& wsl.exe --mount $diskPath
if ($LASTEXITCODE -ne 0) {
    Fail @"
wsl --mount 失败。请依次尝试：
  1. wsl --update，然后重新运行本脚本
  2. 关闭所有打开该卡的资源管理器窗口
  3. 手动把磁盘离线后再运行：
     Get-Disk -Number $DiskNumber | Set-Disk -IsOffline `$true
"@
}

try {
    # --- dependencies inside WSL ------------------------------------------
    if (-not $SkipDeps) {
        Info "检查/安装 WSL 内的构建依赖（clang, lld, rsync, python3）..."
        $depScript = "export DEBIAN_FRONTEND=noninteractive; " +
            "if command -v clang >/dev/null 2>&1 && command -v ld.lld >/dev/null 2>&1 && " +
            "command -v rsync >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then exit 0; fi; " +
            "apt-get update -qq && apt-get install -y -qq clang lld rsync python3"
        & wsl.exe @wslBase -u root -- bash -c $depScript
        if ($LASTEXITCODE -ne 0) {
            Warn "自动安装依赖失败（可能没有网络）。可手动在 WSL 里安装，或加 -SkipDeps"
        }
    }

    # --- copy the repository into the WSL filesystem ----------------------
    $repoWsl = (& wsl.exe @wslBase -u root -- wslpath -a $RepoRoot 2>$null | Out-String).Trim()
    if (-not $repoWsl) { Fail "无法把仓库路径转换成 WSL 路径" }
    Info "复制仓库到 WSL..."
    & wsl.exe @wslBase -u root -- bash -c 'rm -rf /root/zerosnap-deploy && mkdir -p /root/zerosnap-deploy && cp -a "$1"/. /root/zerosnap-deploy/' _ $repoWsl
    if ($LASTEXITCODE -ne 0) { Fail "复制仓库到 WSL 失败" }

    # --- run the shared deployer ------------------------------------------
    $script = "/root/zerosnap-deploy/deploy/deploy.sh"
    & wsl.exe @wslBase -u root -- bash $script --wsl-base $mountBase --yes
    $code = $LASTEXITCODE
    if ($code -ne 0) { Fail "部署失败（退出码 $code）" }
    Info "部署完成。拔出 SD 卡，插到 Pi 上开机即可。"
} finally {
    Info "卸载磁盘..."
    & wsl.exe --unmount $diskPath | Out-Null
}
