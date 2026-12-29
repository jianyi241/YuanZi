# 原字（YuanZi）皮肤包规范（`.yzskin` v1.0）

为了方便你以后自己制作、修改或分享任意角色皮肤，原字输入法定义了统一的跨平台皮肤包格式 **`.yzskin`**（本质是一个标准 `.zip` 压缩包，直接用 `.zip` 或改后缀为 `.yzskin` 均可）。

无需重新编译输入法，打开 **原字控制中心 → 动态皮肤 →「导入皮肤包 (.yzskin / .zip)」** 即可一键安装并立即生效！

---

## 一、目录结构

皮肤包解压后可以是平铺文件，也可以包含一层以皮肤 ID 命名的文件夹（建议 `全小写字母_编号`，如 `furina_custom/`）：

```text
my_character_01.yzskin (ZIP)
└── my_character_01/
    ├── skin.json          # 【必填】皮肤描述、边距、装饰与实时角色配置
    ├── poster.png         # 【实时互动版必填】缩略图与预览静态图
    ├── live.html          # 【实时互动版必填】透明背景 WebGL/Canvas 骨骼页
    ├── actor@2x.yza       # 【雪碧图版】YZA1 单帧 WebP 雪碧图（可选）
    └── decor@2x.png       # 【可选】任意静态装饰图（@2x Retina PNG）
```

导入后会自动安装到：
- **macOS**：`~/Library/Rime/skins/<skin_id>/`
- **Windows**：`%APPDATA%\Rime\skins\<skin_id>\`

---

## 二、两种皮肤模式

### 模式 A：实时骨骼互动皮肤（推荐，如茜特菈莉双衣装版）
在 `skin.json` 中声明 `liveActor` 字段即可自动启用按需加载的透明实时渲染宿主：

```json
{
  "name": "角色名 · 01 皮肤标题",
  "version": "1.0",
  "author": "YourName",
  "liveActor": {
    "html": "live.html",
    "poster": "poster.png",
    "side": "left",
    "size": 146,
    "expandedSize": 170,
    "offsetX": -4,
    "offsetY": -2
  },
  "horizontal": {
    "backgroundImage": "poster.png",
    "imageWidth": 420,
    "imageHeight": 144,
    "stretchModeH": 0, "stretchLeft": 24, "stretchRight": 24,
    "stretchModeV": 0, "stretchTop": 16, "stretchBottom": 16,
    "pinyinMargin": { "top": 64, "bottom": 16, "left": 144, "right": 26 },
    "candidateMargin": { "top": 88, "bottom": 16, "left": 144, "right": 26 },
    "overlays": []
  },
  "vertical": {
    "backgroundImage": "poster.png",
    "imageWidth": 460,
    "imageHeight": 240,
    "stretchModeH": 0, "stretchLeft": 24, "stretchRight": 24,
    "stretchModeV": 0, "stretchTop": 16, "stretchBottom": 16,
    "pinyinMargin": { "top": 38, "bottom": 22, "left": 158, "right": 26 },
    "candidateMargin": { "top": 38, "bottom": 22, "left": 158, "right": 26 },
    "overlays": []
  }
}
```

#### `live.html` 需暴露的标准全局互动接口（`window.citlali` / 宿主事件协议）
宿主会在打字、交互和休眠时自动调用以下方法：
- `window.citlali.setVisible(bool)`：候选框显示/隐藏（隐藏时应停止 `requestAnimationFrame` 实现 0% CPU）
- `window.citlali.key()`：每次按键敲字触发
- `window.citlali.erase()`：退格键触发
- `window.citlali.move(col, row)`：候选词焦点移动时触发（0-indexed，用于眼神跟随）
- `window.citlali.select()`：鼠标轻抚/点击人物或选词时触发（如抱紧玩偶、开心眨眼）

---

### 模式 B：YZA1 雪碧图 / 静态贴图皮肤
不设置 `liveActor`，在 `horizontal.overlays` / `vertical.overlays` 中声明图层，优先自动加载同名 `@2x.yza`（28 字节 `YZA1` 头 + Poster WebP + Atlas WebP），无 `.yza` 时自动回落加载 `@2x.png` / `.png`。

---

## 三、快速打包一个皮肤包
将你的皮肤文件夹压缩成 `.zip`（或改后缀为 `.yzskin`）：
```bash
zip -r my_character_01.yzskin my_character_01/
```
然后在 **原字控制中心 → 动态皮肤 → 导入皮肤包 (.yzskin / .zip)** 选中它即可瞬间上线！
