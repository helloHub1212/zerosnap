# ZeroSnap: pure Windows deployment (no WSL, no ext4 driver).
#
# Windows cannot read the ext4 root partition, so this script only touches the
# FAT boot partition (bootfs), which Windows handles natively.  It copies a
# deployment payload there and adds a one-shot systemd.run= hook to
# cmdline.txt.  On the Pi's next boot, systemd installs ZeroSnap using the
# prebuilt ARMv6 binaries bundled in deploy/prebuilt, removes the hook and
# reboots.  No network or compiler is needed on the Pi.
#
# Usage (from the repository root, in PowerShell):
#   powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1
#   powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1 -BootDrive E
#   powershell -ExecutionPolicy Bypass -File deploy\deploy.ps1 -Yes
#
# Requirements: an SD card already flashed with Raspberry Pi OS Bookworm
# 32-bit *with desktop*, and Windows showing its bootfs volume with a drive
# letter (Explorer usually assigns one).  Nothing needs administrator rights.

[CmdletBinding()]
param(
    [string]$BootDrive = "",
    [switch]$Yes
)

$ErrorActionPreference = "Stop"

function Info([string]$Message) { Write-Host "[deploy] $Message" }
function Warn([string]$Message) { Write-Host "[deploy] 警告：$Message" -ForegroundColor Yellow }
function Fail([string]$Message) { Write-Host "[deploy] 错误：$Message" -ForegroundColor Red; exit 1 }

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path

# --- find the bootfs volume ------------------------------------------------
if ($BootDrive) {
    $letter = $BootDrive.TrimEnd(":", "\")
} else {
    $volumes = @(Get-Volume -ErrorAction SilentlyContinue |
        Where-Object { $_.FileSystemLabel -eq "bootfs" -and $_.DriveLetter })
    if ($volumes.Count -eq 0) {
        Write-Host "[deploy] 当前可见的卷："
        Get-Volume -ErrorAction SilentlyContinue |
            Where-Object { $_.DriveLetter } |
            Format-Table DriveLetter, FileSystemLabel, FileSystemType,
                @{N = "SizeGB"; E = { [math]::Round($_.Size / 1GB, 1) } } -AutoSize | Out-Host
        Fail "没有找到标签为 bootfs 的分区。请确认卡已插入，或用 -BootDrive E 指定盘符"
    }
    if ($volumes.Count -gt 1) {
        $letters = ($volumes | ForEach-Object { $_.DriveLetter }) -join ", "
        Fail "找到多张卡（$letters）。请用 -BootDrive 盘符 指定"
    }
    $letter = $volumes[0].DriveLetter
}

if ($letter -eq $env:SystemDrive.TrimEnd(":")) {
    Fail "拒绝操作 Windows 系统盘 $letter"
}

$boot = "${letter}:\"
if (-not (Test-Path (Join-Path $boot "config.txt"))) {
    Fail "$boot 下没有 config.txt，这不是 Raspberry Pi OS 的启动分区"
}
if (-not (Test-Path (Join-Path $boot "cmdline.txt"))) {
    Fail "$boot 下没有 cmdline.txt，镜像不完整"
}

Info "启动分区：$boot  ($((Get-Volume -DriveLetter $letter).FileSystemLabel))"
Info "仓库：$RepoRoot"

if (-not $Yes) {
    $answer = Read-Host "[deploy] 把 ZeroSnap 写入 $boot，并在 Pi 下次开机时自动安装？[y/N]"
    if ($answer -notmatch '^[yY]') { Fail "已取消" }
}

if (-not (Test-Path (Join-Path $RepoRoot "deploy\prebuilt\zerosnap-ui"))) {
    Warn "缺少 deploy\prebuilt\zerosnap-ui，Pi 上将需要 gcc 才能编译"
}

# --- copy the payload ------------------------------------------------------
$dest = Join-Path $boot "zerosnap-deploy"
Info "复制部署包到 $dest ..."
& robocopy $RepoRoot $dest /MIR /XD .git /XF *.pyc /NFL /NDL /NJH /NJS /NP | Out-Null
$rc = $LASTEXITCODE
if ($rc -ge 8) { Fail "复制失败（robocopy 退出码 $rc）" }

# Git for Windows (core.autocrlf) may have checked the shell scripts and
# systemd units out as CRLF; bash and systemd reject that.  Normalise every
# text file the Pi will parse before writing the card.
$lfExt = @(".sh", ".service", ".timer", ".target", ".desktop", ".conf", ".rules", ".dts", ".py")
$lfFixed = 0
Get-ChildItem -LiteralPath $dest -Recurse -File | Where-Object {
    $lfExt -contains $_.Extension.ToLowerInvariant()
} | ForEach-Object {
    $text = [IO.File]::ReadAllText($_.FullName)
    if ($text.Contains("`r")) {
        [IO.File]::WriteAllText($_.FullName,
            ($text -replace "`r`n", "`n" -replace "`r", "`n"),
            ([Text.UTF8Encoding]::new($false)))
        $script:lfFixed++
    }
}
if ($script:lfFixed -gt 0) { Info "已把 $script:lfFixed 个脚本/配置转换为 LF" }

# --- reset the one-shot markers -------------------------------------------
foreach ($name in @("zerosnap-firstboot.status", "zerosnap-firstboot.done")) {
    Remove-Item -LiteralPath (Join-Path $boot $name) -Force -ErrorAction SilentlyContinue
}
$oldLog = Join-Path $boot "zerosnap-firstboot.log"
if (Test-Path $oldLog) {
    Move-Item -LiteralPath $oldLog -Destination "$oldLog.prev" -Force -ErrorAction SilentlyContinue
}

# --- append the systemd.run hook ------------------------------------------
$cmdlinePath = Join-Path $boot "cmdline.txt"
Copy-Item -LiteralPath $cmdlinePath -Destination "$cmdlinePath.zerosnap.bak" -Force
$line = [IO.File]::ReadAllText($cmdlinePath)
$line = $line -replace '\s*systemd\.run=\S+', ''
$line = $line -replace '\s*systemd\.run_(success|failure)_action=\S+', ''
$line = $line -replace '\s*systemd\.unit=kernel-command-line\.target', ''
$line = ($line -replace '\s+', ' ').Trim()
$hook = "systemd.run=/boot/firmware/zerosnap-deploy/deploy/firstboot.sh " +
        "systemd.run_success_action=reboot systemd.run_failure_action=reboot " +
        "systemd.unit=kernel-command-line.target"
[IO.File]::WriteAllText($cmdlinePath, "$line $hook`n", ([Text.UTF8Encoding]::new($false)))
Info "cmdline.txt：已加入首次开机安装钩子"

# --- flush to the card -----------------------------------------------------
try {
    Write-VolumeCache -DriveLetter $letter -ErrorAction Stop
} catch {
    Warn "无法刷新写缓存：请在任务栏选择“安全删除硬件”后再拔卡"
}

Info "完成。拔卡前请在任务栏“安全弹出”。"
Info "把卡插回 Pi 开机：第一次会自动安装并重启（约 1-3 分钟），之后进入相机。"
Info "如果安装失败，日志在卡的根目录：zerosnap-firstboot.log"
