# 原字（YuanZi）

**原字** 是一套基于开源 Rime 引擎（雾凇拼音 `rime_ice` + 八股文语言模型）深度定制的跨平台中文输入法项目，聚焦 **高性能 GPU 动态角色皮肤**、**本地浏览器控制中心**、**AI 生僻字快查** 与 **Cloudflare R2 多端词库无冲突同步**。

---

## 核心特性

- **高性能 GPU 动态皮肤引擎（YZA1）**
  - 内置 4 个角色系列共 68 套动态皮肤（哥伦比娅、流萤、清宵、芙宁娜）。
  - 自研 `YZA1` 单帧 WebP 雪碧图 + 内嵌静态缩略图格式，通过单纹理 GPU UV 坐标（macOS CoreAnimation `contentsRect` / Windows Direct2D `DrawBitmap`）驱动 24 FPS 动画，窗口提交仅 ~1ms，常驻内存 ~80–130 MB，静默零 CPU 占用。
  - 统一 50pt 纯矢量双环圆角胶囊 + 展开多行网格选词面板 + GPU 弹性打字微动效。
- **内置浏览器控制中心（`http://127.0.0.1:28460`）**
  - **词频与权重分析**：7 / 30 / 90 天每日使用趋势曲线、个人权重分布曲线、Top 100 高频词云、Top 300 个人词库检索与一键遗忘。
  - **动态皮肤中心**：悬停就地 1:1 实时动态预览，一键切换皮肤与互动动作。
  - **标准虚拟键盘**：支持 Mac 国行 78 键 / Windows 标准 87 键 TKL 切换，内置实时 Rime 中文拼音与英文输入。
  - **可视化偏好与词库管理**：三栏映射 `squirrel.custom.yaml` / `default.custom.yaml` / `rime_ice.custom.yaml`，支持在线编辑自定义短语、秒级检索 28.7 MB 雾凇系统词典、运行健康诊断与实时内存监控。
  - **页面热更新**：支持通过 `~/Library/Rime/web_hub.html` 免重装热更新控制中心界面。
- **多端无冲突云同步（Cloudflare R2 + iCloud + `.zip`）**
  - 纯原生 AWS Signature Version 4（S3 协议）直连 Cloudflare R2，零第三方依赖，支持中国大陆与海外双端稳定访问。
  - 按设备隔离备份（`yuanzi/devices/<deviceId>/`）+ 共享自定义短语自动去重合并（`yuanzi/custom_phrase.txt`），支持定时自动同步。
- **AI 生僻字快查**
  - 支持冷门快捷键（默认 `⌃⌥⇧A`）按字形/含义通过 OpenAI 兼容接口快速查字并自动收录到自定义短语库。

---

## 系统架构

```mermaid
flowchart TB
    subgraph Shared["跨平台共享层（Mac / Windows / Mobile 通用）"]
        RIME["Rime 雾凇拼音底座\ndata/rime_ice (cn_dicts + 39MB 八股文模型 + ice_rank/ice_swap Lua)"]
        YZA["YZA1 动态皮肤资源格式\n28B Header + 首帧 WebP 缩略图 + 单帧 WebP 雪碧图"]
        HUB["浏览器控制中心前端\nresources/web_hub.html (127.0.0.1:28460)"]
        R2["Cloudflare R2 多端同步协议 (S3 SigV4)\nyuanzi/devices/<deviceId>/ + 合并 custom_phrase.txt"]
    end

    subgraph MacOS["macOS 版 · 原字（已稳定发布 v1.2.21）"]
        SQ["InputMethodKit + CoreAnimation GPU contentsRect\nsources/SquirrelSkin.swift & SquirrelView.swift"]
        MWEB["本地 NWListener 服务 + CryptoKit R2 引擎\nsources/SquirrelWebHub.swift & SquirrelR2Sync.swift"]
        MAI["AI 找字 + 多行展开面板 + 日统计 SQLite\nsources/SquirrelAILookup.swift & SquirrelJournal.swift"]
    end

    subgraph Win["Windows 版 · 原字（Phase 1 已就绪，Phase 2 开发中）"]
        WEASEL["小狼毫 Weasel + Direct2D 动态皮肤（Phase 2）"]
        WCOMP["Windows 伴侣服务（Phase 1 已可用）\nwindows/yuanzi_companion.py"]
    end

    subgraph Mobile["手机端 · 词库共享"]
        IOS["iPhone 仓输入法 (Hamster) / Android 同文 (Trime)"]
    end

    RIME --> SQ
    YZA --> SQ
    HUB --> MWEB
    R2 <--> MWEB

    RIME --> WEASEL
    YZA --> WEASEL
    HUB --> WCOMP
    R2 <--> WCOMP

    R2 <--> IOS
```

更详细的二进制格式、接口协议与同步规范请见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

---

## 目录与分支管理规范

为保证 **共享资产（词库、前端控制中心、同步协议）单一数据源**，同时让 **不同平台的版本迭代互不干扰**，仓库采用「**平台目录分层 + 独立平台分支**」双轨管理：

### 1. 目录结构
```text
YuanZi/
├── README.md                 # 项目总览与架构说明
├── docs/
│   └── ARCHITECTURE.md       # YZA1 皮肤格式、WebHub API 与 R2 多端同步协议
├── data/
│   ├── rime_ice/             # [跨平台共享] 雾凇词典、八股文语言模型、ice_rank/ice_swap Lua
│   └── squirrel.yaml         # macOS 默认主题配置
├── resources/
│   └── web_hub.html          # [跨平台共享] 浏览器控制中心前端页面
├── sources/                  # [macOS] 原字 Swift 源码（IMK / GPU 皮肤 / WebHub / R2 / AI）
├── scripts/                  # [macOS] 皮肤打包 (pack_skins_webp.py) 与 pkg 安装脚本
├── package/                  # [macOS] 无注销 .pkg 打包配置
├── windows/                  # [Windows] 小狼毫伴侣服务、R2 双向同步与 Windows 适配代码
└── mobile/                   # [Mobile] iPhone 仓输入法 / Android 同文同步配置指南
```

### 2. 分支与版本标签约定
- **`main`**：主干分支，汇总各平台稳定里程碑与跨平台共享底座。
- **`platform/macos`**：macOS 版本独立开发与维护分支，发布标签格式 `macos-v1.x.x`。
- **`platform/windows`**：Windows 版本独立开发与维护分支，发布标签格式 `windows-v0.x.x`。
- 大体积安装包（`.pkg` / `.exe`）与 119 MB `.yza` 皮肤资源包不进入 Git 历史，统一通过 **GitHub Releases** 分发。

---

## 路线图

- [x] **macOS v1.2.21**：GPU `YZA1` 动态皮肤引擎、浏览器控制中心、AI 找字、Cloudflare R2 + iCloud 定时同步、热更新支持。
- [x] **跨平台 R2 同步协议 v2**：按设备目录隔离备份 + `custom_phrase.txt` 自动无冲突合并。
- [x] **Windows Phase 1**：零依赖伴侣服务（`windows/yuanzi_companion.py`）打通小狼毫词库与 R2 双向同步。
- [ ] **Windows Phase 2**：改造小狼毫（Weasel）Direct2D 渲染层支持 `.yza` 动态皮肤与双环胶囊。
- [ ] **Windows Phase 3**：全屏游戏进程自动英文白名单 + 一键 `.exe` 安装器。

---

## 致谢与许可

本项目基于 [Rime / Squirrel（鼠须管）](https://github.com/rime/squirrel)、[雾凇拼音（rime-ice）](https://github.com/iDvel/rime-ice) 与 [Weasel（小狼毫）](https://github.com/rime/weasel) 开源生态构建，遵循 [LICENSE.txt](LICENSE.txt) 开源协议。
