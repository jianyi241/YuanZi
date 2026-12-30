# 原字（YuanZi）Windows 版 1:1 复刻开发规格书

> **给 Windows 端 Antigravity 的交接指南**
> 本文档完整沉淀了 macOS 端（`v1.2.22`，commit `de35848`）全部视觉、交互、性能、词库、AI 找字与多端同步的设计标准与精确数值。Windows 版基于 **小狼毫（Weasel C++ / Direct2D / TSF）** + **雾凇拼音（`rime_ice`）** + **原字控制中心（`windows/yuanzi_hub.py`）** 实现，请严格按本文档做到体验 1:1 对齐。

---

## 0. 项目现状与分支分工

- **GitHub 仓库**：`https://github.com/jianyi241/YuanZi.git`
- **分支策略**：
  - `main`：主干文档与共享底座（`data/rime_ice/`、`resources/web_hub.html`、`docs/`）
  - `platform/macos`：macOS 鼠须管（Squirrel Swift）端，已稳定发布 `macos-v1.2.22`
  - `platform/windows`：Windows 小狼毫（Weasel C++）+ 控制中心端（**当前工作分支**）
- **已完成（Phase 1）**：
  - `windows/yuanzi_hub.py`：完整的本地浏览器控制中心（`http://127.0.0.1:28460`）、托盘图标、开机自启、Cloudflare R2 v2 多端合并同步、3 栏可视化配置、短语与词库检索、68 套皮肤布局与预览 API。
  - `windows/install_yuanzi.bat` / `install_yuanzi.ps1` / `build_windows.ps1` / GitHub Actions 云端自动构建（已验证通过）。
- **待开发（Phase 2 & Phase 3）**：
  - **Phase 2**：在小狼毫（Weasel）Direct2D 渲染层原生集成 `YZA1` 雪碧图动态皮肤引擎 + 双环矢量气泡 + 音符元素 + 打字微交互 + 静默 0% CPU 休眠。
  - **Phase 3**：展开多行候选面板（方向键向下展开、Tab/Shift+Tab、Emoji 独立栏、乱码过滤）+ OpenAI 格式 AI 找字 + 单文件 NSIS/Inno Setup 安装器。

---

## 1. 皮肤资源与 `YZA1` 雪碧图格式（100% 跨平台通用）

Windows 端**直接复用 Mac 端编译好的 68 套 `.yza` 皮肤**（`yuanzi-skins-yza-68.zip`，解压至 `%APPDATA%\Rime\skins\`），无需重新转换素材。

### 1.1 皮肤目录与过滤规则
- 共 **68 套** 皮肤，分 4 个系列：
  - `columbina_01` ~ `columbina_17`（哥伦比娅，17 套）
  - `firefly_01` ~ `firefly_17`（流萤，17 套；**必须过滤隐藏 `firefly_00`**，即使用户旧配置残留 `firefly_00` 也自动回落 `columbina_01`）
  - `qingxiao_01` ~ `qingxiao_17`（清宵，17 套）
  - `furina_01` ~ `furina_17`（芙宁娜，17 套）
- 每个皮肤目录包含 `skin.json`、静态 PNG（`@2x.png`）以及动态图层的 `@2x.yza` 文件。
- 控制中心切换皮肤后写入 `%APPDATA%\Rime\yuanzi_skin.json`：
  ```json
  {
    "selectedSkinID": "columbina_01",
    "randomSkinEnabled": false,
    "interactiveMoodEnabled": true
  }
  ```
  Weasel 监听该文件修改（或通过 IPC / `ReadDirectoryChangesW`）实现**零重启即时换肤**。

### 1.2 `YZA1` 二进制文件格式（28 字节 Little-Endian 头）
```c
struct Yza1Header {
    uint32_t magic;      // 0x31415A59 ("YZA1" little-endian)
    uint32_t frameW;     // 单帧像素宽 (1..2048)
    uint32_t frameH;     // 单帧像素高 (1..2048)
    uint32_t cols;       // 雪碧图列数 (>=1)
    uint32_t count;      // 总帧数 (1..600)
    uint32_t delayMs;    // 每帧时长毫秒 (clamp >= 16ms, 通常 42ms ≈ 24fps)
    uint32_t posterLen;  // 第 0 帧静态 WebP 预览图字节数
};
// 偏移 [28 .. 28 + posterLen)           : Poster 单帧 WebP（用于缩略图瞬时解码）
// 偏移 [28 + posterLen .. EOF)          : Atlas 单帧 WebP 雪碧图（cols × rows 网格）
```
- **Windows 解码建议**：用 `libwebp`（静态链接，体积 < 300 KB，不依赖系统 WIC WebP 扩展是否安装）一次性将 Atlas WebP 解码为 premultiplied `BGRA32`，上传为**单张** `ID2D1Bitmap` 纹理。
- **渲染核心原则（极其重要）**：
  - **绝对不要**把雪碧图裁剪成 N 张独立位图！
  - 用 Direct2D `renderTarget->DrawBitmap(atlasBitmap, destRect, 1.0f, D2D1_BITMAP_INTERPOLATION_MODE_LINEAR, srcRect)` 按当前帧索引 `idx` 计算 `srcRect = {(idx % cols) * frameW, (idx / cols) * frameH, frameW, frameH}` 直接绘制！
  - **缓存上限**：`maxCachedSkins = 1`（内存中只常驻当前 1 套皮肤的 GPU 纹理，内存占用控制在 30~60 MB 以内）。
  - **静默休眠**：候选框 `Hide()` 时**立刻停止动画定时器（`KillTimer`）**，确保不打字时 **0% CPU**；`Show()` 时恢复。

---

## 2. 候选框视觉与几何 1:1 规范（参考 `sources/SquirrelSkin.swift`）

### 2.1 纯矢量双环气泡（替代模糊的 9-patch 背景 PNG）
- **外环**：
  - 矩形：`bubbleRect = { bInsets.left + 1, bInsets.top + 1, panelW - bInsets.left - bInsets.right - 2, panelH - bInsets.top - bInsets.bottom - 2 }`
  - 圆角半径：`radius = min(22.0f, min(bubbleRect.width, bubbleRect.height) * 0.36f)`
  - 填充色：`rgba(250, 249, 252, 0.99)`
  - 描边色：系列主题色，线宽 `2.0 DIP`
  - 阴影：`rgba(56, 36, 66, 0.16)`，模糊半径 `4.0 DIP`，偏移 `(0, 1.5)`
- **内环**：
  - 矩形：`bubbleRect.inset(2.1, 2.1)`，圆角 `max(4.0f, radius - 2.1f)`
  - 填充：无；描边色：系列主题色 **22% 透明度**，线宽 `2.2 DIP`
- **4 套系列主题色（sRGB）**：
  - `columbina`（哥伦比娅）：`#654569` — `rgb(101, 69, 105)`
  - `firefly`（流萤）：`#386E5E` — `rgb(56, 110, 94)`
  - `qingxiao`（清宵）：`#214570` — `rgb(33, 69, 112)`
  - `furina`（芙宁娜）：`#334282` — `rgb(51, 66, 130)`

### 2.2 统一单行胶囊尺寸与 4 系列边距修正
所有 4 个系列在**单行横向 + 拼音内嵌（`inline_preedit = true`）**模式下，气泡高度统一为约 **50.5 DIP**（与哥伦比娅/清宵一致，防止流萤和芙宁娜气泡过大）：

1. **基础 `bubbleInsets`**：从 `skin.json` 的 `backgroundImage` alpha > 32 的非透明边界自动测算（缺省回落：横向 `top:40.5, bottom:29.5, left:9.5, right:21.5`，竖向 `top:33.5, bottom:28.5, left:10.5, right:22.5`）。
2. **`effectiveBubbleInsets`（横向无 preedit 时）**：
   - `firefly_*`：`top += 30.5`, `bottom += 1.5`
   - `furina_*`：`top += 54.5`, `bottom += 1.0`
   - 其他（`columbina_*` / `qingxiao_*`）：`top += 13.5`
3. **`effectiveTextInsets`**：
   - 横向无 preedit：
     - `firefly_*`：`top = 79.5`
     - `furina_*`：`top = 105.0`
     - 其他：`top = max(0, pinyinMargin.top + 17.5)`
   - 展开多行面板时（`furina_*`）：`top: 46.0, bottom: 34.0, left: 28.0, right: 142.0`（与哥伦比娅紧凑留白对齐）。
4. **Overlay 位置微调（`effectiveOverlayFrame`）**：
   - `*_sword.png`：`y = max(0, effectiveBubbleInsets.top - h * 0.52)`
   - `*_bag.png`：`x = max(0, candidateMargin.left - w - 5)`
   - 横向无 preedit + `topAnchor == 1` + 文件名含 `singing_notes`：`y += 11.5`
   - 横向无 preedit + `firefly_*` + `topAnchor == 1`：`y += 17.0`
5. **去冗余元素**：
   - **去掉所有旧翻页箭头**（`pageUp` / `pageDown`、`◀ ▶`、`< >`），保持极简统一；
   - **去掉 Rime 的 `‸`（soft_cursor）符号**（`soft_cursor: false`）；
   - 仅在横向可展开时，在最后一个候选词右侧 `+6 DIP`、垂直居中位置绘制纯矢量展开小箭头 `⌄`（18×18 命中区，线宽 `1.7 DIP`，主题色 85% 透明），展开后变为向上 `⌃`。

### 2.3 哥伦比娅左右音符元素（60fps 矢量动画）
- 适用范围：
  - 左侧双八分音符 `♫`：`columbina_*` 且不是 `columbina_01`、`columbina_15`；位置 `(actor.minX + actor.w * 0.02, actor.minY + actor.h * 0.44, 18, 18)`
  - 右侧单八分音符 `♪`：`columbina_*` 且不是 `columbina_01`、`columbina_02`；位置 `(actor.maxX - actor.w * 0.15, actor.minY + actor.h * 0.56, 18, 18)`
- 颜色：`rgba(196, 56, 98, 0.94)`，带上下柔和正弦漂浮（±1.6 DIP，周期 1.55~1.75s）与轻微摇摆（±0.14 rad）。

### 2.4 角色打字微交互（弹性反馈）
- 人物图层锚点设在底部中心 `(0.5, 1.0)`：
  - **按键打字**（节流 85ms）：`scaleY: 0.955 → 1.0`，`scaleX: 1.035 → 1.0`（轻压回弹）
  - **选词上屏**：`translateY: -5.5 → 0`，`rotate: +2° → 0°`（开心轻跳）
  - **退格删除**：`translateX: -3.5 → 0`（轻颤）
- **交互换动作**：开启 `interactiveMoodEnabled` 时，累计上屏 5 次后在后台线程预加载同一角色的另一套姿势，下次候选框打开时无缝切换。
- **切忌**：改变窗口尺寸时只更新位置坐标，**绝不重置当前帧动画进度**。

---

## 3. 输入体验、展开面板与 AI 找字 1:1 规范

### 3.1 词库与输入行为
- **词库底座**：`data/rime_ice/`（雾凇拼音 + 39 MB 八股文模型 `zh-hans-t-essay-bgw.gram` + `lua/ice_rank.lua` 个人权重排序 + `emoji`）。
- **中文标点直出**：中文标点符号直接上屏，不弹候选框。
- **中英文切换**：`Caps Lock` / `Shift` 切换中英文时，未上屏的英文字母按 `commit_code` 直接上屏，不清空丢失；英文模式下立刻隐藏候选框，不闪烁。
- **豆腐块乱码过滤**：展示候选词前用 DirectWrite（对应 Mac 的 CoreText）校验每个标量，过滤 `U+FFFD`、私有区（`U+E000..F8FF`、`>=U+F0000`）、非字符以及无字形/扩展 B-I 生僻区（`U+20000..3FFFF`），彻底杜绝 `[?]` 乱码方块。

### 3.2 展开多行候选面板（Phase 3）
- 横向单行模式下按 **方向键向下 `↓`**（或点击 `⌄`）原地平滑展开多行网格（锚点锁定，避免靠近屏幕底部时乱跳）。
- 候选序号不破坏汉字列对齐（等宽左对齐）；滚动条采用 `auto` 风格（默认隐藏，滚动时出现）。
- 底部标签栏支持 `Tab` 正向切换、`Shift+Tab` 反向切换（展开态下拦截纯 `Shift` 键，防止触发中英文切换或关闭面板）。
- **表情标签**：切换到表情栏时显示完整表情分类，不与当前输入拼音绑定；与拼音对应的表情直接混排在常规候选词里。

### 3.3 AI 生僻字找字（Phase 3）
- **设计宗旨**：「只在需要找生僻字时用冷门快捷键唤出，正常打字绝不打扰」，仅需支持 **OpenAI 兼容 API 格式**（`baseURL` / `apiKey` / `model`，支持复制粘贴）。
- **默认冷门快捷键**：`Ctrl + Alt + Shift + A`（可在设置中自定义或关闭）。
- **已验证的系统提示词（System Prompt）**：
  ```text
  你是中文生僻字、异体字与汉字反查专家。用户会用拆字结构、偏旁组合、读音线索或含义描述一个不认识或难打的汉字/词语。
  请严格只返回一个非空 JSON 数组（不要输出 markdown 代码块或额外废话），给出 3~8 个最相关的汉字或词语候选，按匹配度从高到低排序。
  示例1：输入“三个龙” -> [{"char":"龘","pinyin":"dá","meaning":"三龙，龙腾之貌"},{"char":"龖","pinyin":"dá","meaning":"双龙飞腾"}]
  示例2：输入“左边火右边华” -> [{"char":"烨","pinyin":"yè","meaning":"火光盛大、光辉灿烂"},{"char":"桦","pinyin":"huà","meaning":"木字旁，桦树"}]
  规则：
  1. 严禁返回空数组；若描述较模糊，也要给出最接近的候选字。
  2. char 必须是准确的目标汉字或词；pinyin 必须带声调；meaning 控制在 12 字以内。
  ```
- **选中上屏必做 3 件事**：
  1. **先清空当前 Rime 未打完的拼音**（`clear_composition`，防止残余拼音跟在生僻字后面）；
  2. 每次重新打开 AI 找字时清空上次结果；
  3. 选中的字/词自动去重写入 `%APPDATA%\Rime\custom_phrase.txt`（权重默认 `500`），以后直接打拼音就能出来，且自动通过 R2 同步到 Mac！

---

## 4. Cloudflare R2 多端同步协议 v2（与 Mac 100% 互通）

Mac 与 Windows 共享同一个 Cloudflare R2 桶，使用纯 S3 Signature V4（`region = "auto"`, `service = "s3"`）：

```text
yuanzi/
├── custom_phrase.txt                  # 全端无冲突合并后的共享自定义短语表（高权重胜出、按词+码去重）
├── backup-mac.zip                     # Mac 端最新全量快照
├── backup-windows.zip                 # Windows 端最新全量快照
├── manifest.json                      # 最近一次同步元信息
└── devices/
    ├── <mac-deviceId>/
    │   ├── backup.zip                 # 设备独立备份（永不互相覆盖）
    │   ├── custom_phrase.txt
    │   └── manifest.json
    └── <win-deviceId>/
        ├── backup.zip
        ├── custom_phrase.txt
        └── manifest.json
```

- **推（Push）**：上传本机独立 `backup.zip` + 平台 `backup-windows.zip` + 本机 `custom_phrase.txt` → 拉取 `yuanzi/custom_phrase.txt` 及其他设备的 `custom_phrase.txt` 做合并 → 写回云端与本机并部署。
- **拉（Pull）**：还原 `backup-windows.zip` → 再拉取 `yuanzi/custom_phrase.txt` 与本机合并 → 部署。
- **线程安全**：所有 R2 网络请求必须在独立后台线程执行，绝不阻塞 `127.0.0.1:28460` 本地控制中心。

---

## 5. 开发与踩坑避雷清单（Mac 端实战总结）

1. **切勿在候选框里使用裁剪子图或逐帧解码 APNG/WebP**：Windows Direct2D 必须用单张 `ID2D1Bitmap` + `sourceRect` UV 动画，否则高刷屏/游戏场景会掉帧。
2. **高 DPI 适配（100% / 125% / 150% / 200%）**：`skin.json` 与本文档所有数值均为 **DIP（逻辑像素）**，`@2x.yza` 为 2× 物理分辨率，Direct2D 原生以 DIP 绘制即可自动适配任意缩放比例。
3. **游戏全屏兼容**：Weasel 候选窗口必须保持 `WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_LAYERED`，绝对不能抢夺游戏窗口焦点；建议在 `weasel.custom.yaml` 为常见全屏游戏进程预留英文模式选项。
4. **打包与升级**：覆盖升级安装器绝不能删除 `%APPDATA%\Rime\` 下的 `custom_phrase.txt`、`*.userdb`、`yuanzi_win_state.json`。
5. **验收标准**：
   - 空闲静默 CPU = `0%`，内存 < `80 MB`；
   - 切换 68 套皮肤瞬时生效，单行气泡高度 4 系列统一（~50.5 DIP）；
   - Mac 端新增一条自定义短语 → R2 同步 → Windows 端点击 R2 拉取/同步 → 小狼毫直接打出该短语。
