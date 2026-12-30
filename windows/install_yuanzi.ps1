# 原字（YuanZi）Windows 一键安装脚本（Phase 1）
# 自动部署雾凇拼音词库与配置到 %APPDATA%\Rime，安装 YuanZiHub.exe 托盘助手并触发小狼毫部署。
# 严格保留用户现有的 custom_phrase.txt、*.userdb 与同步配置。

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RimeDir = Join-Path $env:APPDATA "Rime"
$AppDir = Join-Path $env:LOCALAPPDATA "YuanZi"

Write-Host "[1/5] 检查小狼毫（Weasel）输入法安装状态..." -ForegroundColor Cyan
$WeaselDeployer = $null
foreach ($pf in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) {
    if ([string]::IsNullOrEmpty($pf)) { continue }
    $found = Get-ChildItem -Path (Join-Path $pf "Rime") -Filter "WeaselDeployer.exe" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) {
        $WeaselDeployer = $found.FullName
        break
    }
}

if (-not $WeaselDeployer) {
    Write-Host "未检测到小狼毫（Weasel）。正在为您打开官方下载页，请安装小狼毫后再重新运行本脚本。" -ForegroundColor Yellow
    Start-Process "https://github.com/rime/weasel/releases/latest"
    exit 1
}
Write-Host "已找到小狼毫：$WeaselDeployer" -ForegroundColor Green

Write-Host "[2/5] 复制原字词库与算法方案到 $RimeDir ..." -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $RimeDir | Out-Null

$RimeIceSrc = Join-Path $ScriptDir "rime_ice"
if (-not (Test-Path $RimeIceSrc)) {
    $RimeIceSrc = Join-Path (Split-Path -Parent $ScriptDir) "data\rime_ice"
}

if (Test-Path $RimeIceSrc) {
    Get-ChildItem -Path $RimeIceSrc | ForEach-Object {
        if ($_.Name -eq "custom_phrase.txt" -and (Test-Path (Join-Path $RimeDir "custom_phrase.txt"))) {
            Write-Host "  保留已有个人 custom_phrase.txt" -ForegroundColor DarkGray
            return
        }
        Copy-Item -Path $_.FullName -Destination $RimeDir -Recurse -Force
    }
}

Write-Host "[3/5] 写入原字 Windows 默认配置（不覆盖已有个人自定义）..." -ForegroundColor Cyan
$CfgSrc = Join-Path $ScriptDir "weasel_default_config"
if (Test-Path $CfgSrc) {
    Get-ChildItem -Path $CfgSrc -Filter "*.yaml" | ForEach-Object {
        $dst = Join-Path $RimeDir $_.Name
        if (-not (Test-Path $dst)) {
            Copy-Item -Path $_.FullName -Destination $dst -Force
            Write-Host "  已写入 $($_.Name)" -ForegroundColor Green
        } else {
            Write-Host "  保留已有 $($_.Name)" -ForegroundColor DarkGray
        }
    }
}

Write-Host "[4/5] 安装原字控制中心与多端同步助手（YuanZiHub）..." -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
$HubExeSrc = Join-Path $ScriptDir "YuanZiHub.exe"
$InstalledExe = $null

if (Test-Path $HubExeSrc) {
    Get-Process -Name "YuanZiHub" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 400
    Copy-Item -Path $HubExeSrc -Destination (Join-Path $AppDir "YuanZiHub.exe") -Force
    $InstalledExe = Join-Path $AppDir "YuanZiHub.exe"

    # 创建开始菜单快捷方式
    $StartMenu = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs"
    $WshShell = New-Object -ComObject WScript.Shell
    $Shortcut = $WshShell.CreateShortcut((Join-Path $StartMenu "原字控制中心.lnk"))
    $Shortcut.TargetPath = $InstalledExe
    $Shortcut.WorkingDirectory = $AppDir
    $Shortcut.Description = "原字输入法 Windows 控制中心与多端 R2 同步助手"
    $Shortcut.Save()
    Write-Host "  已安装至 $InstalledExe 并创建开始菜单快捷方式" -ForegroundColor Green
}

Write-Host "[5/5] 触发小狼毫重新部署并启动原字控制中心..." -ForegroundColor Cyan
Start-Process -FilePath $WeaselDeployer -ArgumentList "/deploy"

if ($InstalledExe) {
    Start-Process -FilePath $InstalledExe
} elseif (Test-Path (Join-Path $ScriptDir "yuanzi_hub.py")) {
    Start-Process -FilePath "python" -ArgumentList "`"$(Join-Path $ScriptDir 'yuanzi_hub.py')`""
}

Write-Host ""
Write-Host "安装完成！浏览器将自动打开原字控制中心 (http://127.0.0.1:28460/#storage)。" -ForegroundColor Green
Write-Host "在「Cloudflare R2 同步」中填入与 Mac 相同的密钥，即可实现双端词库自动合并同步！" -ForegroundColor Green
