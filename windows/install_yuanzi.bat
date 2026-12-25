@echo off
chcp 65001 >nul
echo ============================================
echo   原字（YuanZi）Windows 一键安装与词库部署
echo ============================================
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install_yuanzi.ps1"
pause
