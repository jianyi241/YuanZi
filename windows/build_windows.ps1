# 在 Windows (x64) 环境下打包 YuanZiHub.exe 与完整一键安装包 YuanZi-Windows-Phase1-x64.zip
$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$WinDir = Join-Path $RepoRoot "windows"
$BuildOut = Join-Path $WinDir "dist_pkg"

Write-Host "==> 安装构建依赖..." -ForegroundColor Cyan
python -m pip install --upgrade pip
pip install -r (Join-Path $WinDir "requirements-build.txt")

Write-Host "==> 生成原字 Windows 图标 (yuanzi.ico)..." -ForegroundColor Cyan
$IconPath = Join-Path $WinDir "yuanzi.ico"
python -c @"
from PIL import Image, ImageDraw
img = Image.new('RGBA', (256, 256), (0, 0, 0, 0))
d = ImageDraw.Draw(img)
d.rounded_rectangle([16, 16, 240, 240], radius=64, fill=(37, 99, 235, 255))
d.polygon([(128, 48), (208, 128), (128, 208), (48, 128)], outline=(255, 255, 255, 255), width=16)
d.polygon([(128, 88), (168, 128), (128, 168), (88, 128)], fill=(255, 255, 255, 255))
img.save(r'$IconPath', format='ICO', sizes=[(256,256),(128,128),(64,64),(48,48),(32,32),(16,16)])
"@

Write-Host "==> 使用 PyInstaller 打包独立免依赖 YuanZiHub.exe ..." -ForegroundColor Cyan
$WebHubHtml = Join-Path $RepoRoot "resources\web_hub.html"
pyinstaller `
    --noconfirm `
    --clean `
    --onefile `
    --noconsole `
    --name "YuanZiHub" `
    --icon "$IconPath" `
    --add-data "$WebHubHtml;." `
    --distpath (Join-Path $WinDir "dist") `
    --workpath (Join-Path $WinDir "build_tmp") `
    --specpath (Join-Path $WinDir "build_tmp") `
    (Join-Path $WinDir "yuanzi_hub.py")

Write-Host "==> 组装 YuanZi-Windows-Phase1-x64.zip ..." -ForegroundColor Cyan
if (Test-Path $BuildOut) { Remove-Item -Recurse -Force $BuildOut }
New-Item -ItemType Directory -Force -Path $BuildOut | Out-Null

Copy-Item (Join-Path $WinDir "dist\YuanZiHub.exe") $BuildOut -Force
Copy-Item (Join-Path $WinDir "install_yuanzi.bat") $BuildOut -Force
Copy-Item (Join-Path $WinDir "install_yuanzi.ps1") $BuildOut -Force
Copy-Item (Join-Path $WinDir "weasel_default_config") (Join-Path $BuildOut "weasel_default_config") -Recurse -Force

$RimeIceSrc = Join-Path $RepoRoot "data\rime_ice"
if (Test-Path $RimeIceSrc) {
    Copy-Item $RimeIceSrc (Join-Path $BuildOut "rime_ice") -Recurse -Force
}

@"
原字（YuanZi）Windows 版（Phase 1）使用说明
==========================================
1. 请先确保已安装小狼毫（Weasel）输入法：
   https://github.com/rime/weasel/releases/latest
2. 双击本目录中的 install_yuanzi.bat 一键完成词库部署与控制中心安装。
3. 控制中心会自动在浏览器打开 http://127.0.0.1:28460/#storage
   并在右下角系统托盘驻留（支持右键开启「开机自动启动」）。
4. 在控制中心填入与 Mac 相同的 Cloudflare R2 信息，即可实现双端词库自动合并同步！
"@ | Set-Content -Encoding UTF8 (Join-Path $BuildOut "README-使用说明.txt")

$ZipPath = Join-Path $WinDir "YuanZi-Windows-Phase1-x64.zip"
if (Test-Path $ZipPath) { Remove-Item -Force $ZipPath }
Compress-Archive -Path (Join-Path $BuildOut "*") -DestinationPath $ZipPath -CompressionLevel Optimal
Write-Host "==> 打包完成：$ZipPath" -ForegroundColor Green
