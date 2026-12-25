# 原字 · Windows 版（Phase 1：词库共享与多端 R2 同步）

基于开源 Rime **小狼毫（Weasel）** + **雾凇拼音（`rime_ice`）** + **原字 Windows 伴侣服务**，让你在 Windows 游戏电脑上立刻与 Mac 共用同一套个人词库、自定义短语和 Cloudflare R2 云端同步。

## 快速上手（3 步）

1. **安装小狼毫（Weasel）**：从 [rime/weasel](https://github.com/rime/weasel/releases) 下载安装最新 Windows 版小狼毫。
2. **导入原字词库底座**：将本仓库 `data/rime_ice/` 下的文件复制到 `%APPDATA%\Rime\`，并在小狼毫中点一次「重新部署」。
3. **运行原字 Windows 伴侣服务**：
   ```powershell
   python windows/yuanzi_companion.py
   ```
   浏览器会自动打开 `http://127.0.0.1:28460/#storage`：
   - 填入与 Mac 端相同的 **Cloudflare R2** 凭证（设备标识自动生成如 `win-xxx`）；
   - 点击 **「立即上传到 R2」** 即可自动完成 Mac ↔ Windows 的 `custom_phrase.txt` 无冲突合并同步并自动部署小狼毫！

## 后续路线
- **Phase 2**：基于小狼毫 Direct2D 渲染层移植 `.yza` 单纹理 GPU 雪碧图动态皮肤引擎与双环矢量胶囊。
- **Phase 3**：全屏游戏进程自动英文白名单 + 一键打包 Windows 安装器。
