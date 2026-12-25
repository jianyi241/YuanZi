# 原字 · 手机端词库共享指南

手机端推荐使用 Rime 生态原生输入法，与 Mac / Windows 共用同一个 Cloudflare R2 桶中的 `yuanzi/custom_phrase.txt` 及 `rime_ice` 词库：

- **iPhone / iPad**：[仓输入法（Hamster）](https://apps.apple.com/app/id6446612242)
  - 内置 Rime 引擎与雾凇拼音方案；
  - 支持直接通过 iCloud Drive（`YuanziSync`）或 S3 / WebDAV 同步个人词库与 `custom_phrase.txt`。
- **Android**：[同文输入法（Trime）](https://github.com/osfans/trime) 或 Fcitx5-Android (Rime)
  - 将本仓库 `data/rime_ice/` 放入 Rime 用户目录，并通过 R2 / WebDAV 同步 `yuanzi/custom_phrase.txt` 即可与电脑端共享自定义短语。
