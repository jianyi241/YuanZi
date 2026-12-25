# 原字（YuanZi）技术架构文档

本文档记录「原字」跨平台共享的 3 项核心技术协议，确保 macOS、Windows 与移动端实现完全一致。

---

## 1. YZA1 动态皮肤容器格式（`.yza`）

为解决 Apple `ImageIO` 解码多帧动态 WebP 存在 $O(N^2)$ 耗时以及 `CAKeyframeAnimation(contents)` 跨进程拷贝裁剪子图导致 `WindowServer` 卡顿的问题，原字采用自研单文件雪碧图容器 `YZA1`：

### 二进制布局（Little-Endian）
| 偏移 | 长度 | 字段 | 说明 |
| --- | --- | --- | --- |
| `0` | 4B | `magic` | 固定 ASCII `"YZA1"` (`0x31415A59`) |
| `4` | 4B | `frameW` | 单帧像素宽度 |
| `8` | 4B | `frameH` | 单帧像素高度 |
| `12` | 4B | `cols` | 雪碧图列数（近正方形排布） |
| `16` | 4B | `count` | 总帧数（24 FPS 序列通常 60–90 帧） |
| `20` | 4B | `delayMs` | 单帧播放时长（毫秒，默认 `42` ms ≈ 24 FPS） |
| `24` | 4B | `posterLen` | 内嵌首帧静态 WebP 字节长度 |
| `28` | `posterLen` | `poster` | 静态 WebP 首帧（卡片缩略图 `< 1ms` 解码） |
| `28 + posterLen` | 剩余字节 | `atlas` | 单帧 WebP 雪碧图（`cols × rows` 网格） |

### 渲染方式
- **macOS**：单次解码 `atlas` 为 1 张 `CGImage`，通过 `CAKeyframeAnimation(keyPath: "contentsRect")` 在 GPU 上切换 UV 矩形（窗口提交耗时 ~1.4 ms）。
- **Windows（Direct2D）**：单次解码 `atlas` 为 1 张 `ID2D1Bitmap`，按帧索引计算源矩形 `D2D1_RECT_F` 调用 `DrawBitmap` 硬件切片绘制。
- **Web 预览**：`/api/skin/asset/<id>/<file>` 直接透传 `atlas` WebP 字节流，浏览器 Canvas 按 `layout` 坐标 1:1 绘制所有挂件与动画。

---

## 2. Cloudflare R2 多端同步协议（v2）

采用标准 **S3 AWS Signature Version 4 (`AWS4-HMAC-SHA256`)**，Region 固定 `auto`，路径风格 `<endpoint>/<bucket>/<key>`：

```text
<bucket>/
└── yuanzi/
    ├── custom_phrase.txt               # 全端合并后的共享自定义短语（UTF-8 TSV）
    ├── manifest.json                   # 最新活跃设备摘要
    ├── backup-mac.zip                  # macOS 最新完整备份（兼容旧版拉取）
    └── devices/
        ├── <mac-device-id>/
        │   ├── backup.zip              # 该 Mac 设备的完整个人数据快照
        │   ├── custom_phrase.txt       # 该设备提交的自定义短语
        │   └── manifest.json           # 设备名、平台、更新时间
        └── <win-device-id>/
            ├── backup.zip              # 该 Windows 设备的完整个人数据快照
            ├── custom_phrase.txt       # 该设备提交的自定义短语
            └── manifest.json
```

### 无冲突合并规则
1. 每台设备只覆盖写入自己的 `yuanzi/devices/<deviceId>/` 目录，绝不破坏其他设备的专属配置或二进制数据库。
2. 每次同步时拉取 `yuanzi/custom_phrase.txt` 与全部 `yuanzi/devices/*/custom_phrase.txt`，按 `(word, code)` 去重并保留更高权重，回写到云端共享文件与本机 `custom_phrase.txt`。

---

## 3. 本地控制中心 HTTP API（`127.0.0.1:28460`）

| 接口 | 说明 |
| --- | --- |
| `GET /` | 返回 `web_hub.html`（优先读取用户目录热更新覆盖文件） |
| `GET /api/words?days=30` | 词频趋势曲线、个人权重分布、Top 100 词云与 Top 300 权重表 |
| `GET /api/skins` / `/api/skin/layout/<id>` | 68 套皮肤列表与 1:1 真实布局几何坐标 |
| `GET /api/rime/query?code=...` | 虚拟键盘中文拼音实时 Rime 候选词查询 |
| `GET / POST /api/prefs` | 3 份 YAML 配置的可视化表单读写与自动部署 |
| `GET / POST /api/phrases` | `custom_phrase.txt` 在线增删改查 |
| `GET /api/dict/search` | 28.7 MB `cn_dicts` 词典实时分页检索 |
| `GET /api/diagnostics` | 引擎红/黄/绿健康诊断与实时物理内存占用 |
| `GET / POST /api/r2/*` | Cloudflare R2 凭证保存、连接测试、推送合并与拉取恢复 |
