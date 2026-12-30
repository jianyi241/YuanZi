# 原字 · Windows 版（Phase 1：词库共享、托盘控制中心与多端 R2 同步）

基于开源 Rime **小狼毫（Weasel）** + **雾凇拼音（`rime_ice`）** + **原字控制中心 Windows 助手（`YuanZiHub.exe`）**，让你在 Windows 10/11 电脑上与 Mac 共用同一套词库、排序算法与 Cloudflare R2 自动同步。

## 打包与获取方式（GitHub Actions 云端自动构建）

1. 在 GitHub 仓库网页上新建 `.github/workflows/build-windows.yml`，内容直接复制 [github-workflow-windows.yml](github-workflow-windows.yml)。
2. 每次推送到 `platform/windows` 分支（或在 Actions 页面手动点击 **Run workflow**），GitHub `windows-latest` 会自动构建出独立免装 Python 的 **`YuanZi-Windows-Phase1-x64.zip`**。
3. 在 Windows 游戏电脑下载解压后，双击 **`install_yuanzi.bat`** 即可一键完成：
   - 自动检测小狼毫（Weasel）并将原字 `rime_ice` 词库、八股文模型、`ice_rank` 排序与默认配置部署到 `%APPDATA%\Rime\`（严格保留已有个人词库）；
   - 安装 `YuanZiHub.exe` 到 `%LOCALAPPDATA%\YuanZi\` 并创建开始菜单快捷方式；
   - 自动触发小狼毫部署，并在右下角系统托盘驻留，浏览器打开 `http://127.0.0.1:28460/#storage`。

## 功能清单（Phase 1）
- **多端 Cloudflare R2 双向合并同步**：与 Mac 端 v2 协议 100% 互通（`yuanzi/devices/<deviceId>/backup.zip` 独立备份 + `yuanzi/custom_phrase.txt` 多端无冲突合并 + 后台定时自动同步）。
- **与 Mac 同款浏览器控制中心**：3 栏可视化小狼毫配置、自定义短语在线编辑、28 MB 基础词库检索、OneDrive/本地同步、`.zip` 一键导入导出、运行诊断。
- **系统托盘与开机自启**：右键托盘即可一键打开控制中心、立即 R2 同步、重新部署小狼毫、开关开机自动启动。

## 后续路线
- **Phase 2**：基于小狼毫（Weasel C++ / Direct2D）移植 `.yza` 单纹理 GPU 雪碧图动态皮肤引擎（直接复用 Mac 端 68 套 `.yza` 皮肤资源）。
- **Phase 3**：展开多行候选面板 + OpenAI 格式 AI 找字 + NSIS 单文件安装器。
