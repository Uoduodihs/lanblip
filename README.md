<div align="center">

<img src="docs/images/showcase-hero.png" alt="Lanblip 菜单栏与核心功能总览" width="900" />

<br />

# Lanblip

**轻量、纯原生 Swift 编写的 macOS 菜单栏截屏 · 贴图 · 相机快拍 · 录屏 / GIF 剪辑工具**

[![Release](https://img.shields.io/github/v/release/Uoduodihs/lanblip?style=flat-square&color=2b7a68)](https://github.com/Uoduodihs/lanblip/releases/latest)
[![macOS](https://img.shields.io/badge/macOS-14.0%2B-141c1d?style=flat-square&logo=apple&logoColor=white)](https://github.com/Uoduodihs/lanblip/releases/latest)
[![Universal DMG](https://img.shields.io/badge/Universal%20DMG-2.5%20MB-fa4738?style=flat-square)](https://github.com/Uoduodihs/lanblip/releases/latest)
[![License: MIT](https://img.shields.io/badge/License-MIT-4e7d70?style=flat-square)](LICENSE)

[**下载最新版本 (.dmg)**](https://github.com/Uoduodihs/lanblip/releases/latest) · [**更新日志**](CHANGELOG.md) · [**反馈问题**](https://github.com/Uoduodihs/lanblip/issues)

</div>

---

> 系统要求：macOS 14.0 (Sonoma) 及以上，支持 Apple Silicon 与 Intel（Universal 通用安装包仅 **2.5 MB**，应用本体约 **4.8 MB**，基于 ScreenCaptureKit 与 AVFoundation）。

## 核心功能

### 1. Snipaste 风格区域截屏与标注（默认 `F1`）

<img src="docs/images/showcase-screenshot.png" alt="区域截屏与标注示意图" width="880" />

- **零延迟瞬间定格**：触发瞬间光标立即变为小十字，自动识别并吸附多显示器窗口边框，支持菜单栏展开状态下直接按键截屏
- **全边界 8 向缩放**：鼠标悬停在选区四角与四条边框任意位置均自动切换原生方向箭头并支持拖拽微调
- **实时像素放大镜与取色器**：按 `Shift` 切换 HEX / RGB，按 `C` 一键复制色值
- **8 种标注工具**：矩形、椭圆、箭头/直线、画笔、记号笔、像素马赛克/高斯模糊、文字标签、序号标注，支持 `⌘Z` / `⌘⇧Z` 撤销重做
- **一站式操作**：一键复制到剪贴板、另存为 PNG、贴到屏幕置顶，或直接转为录制当前选区

### 2. 录屏、画中画与迷你时间线剪辑（默认 `F4`）

<img src="docs/images/showcase-recording.png" alt="区域录屏与迷你时间线剪辑示意图" width="880" />

- **自由框选与智能避让**：支持自由框选、全屏录制或复用上次区域；悬浮工具栏、控制条与画中画自动避开 macOS Dock（含左/右/下常驻与自动隐藏）与顶部菜单栏
- **丰富录制选项**：实时切换 30/60 FPS、Retina 分辨率、鼠标指针、系统音频、麦克风与摄像头画中画（圆形 / 圆角方形 / 16:9 横屏），内置纯代码合成的轻柔开始/结束提示音
- **内置迷你剪辑器**：录完即刻预览，支持首尾裁切、按播放头分割（`B`）、删段/恢复（`⌫`）、分段倍速与画面裁剪（`C`）
- **GIF / MP4 快速分享**：一键切换导出格式，支持直接拖拽文件芯片到聊天软件或 Finder，或 `⌘C` 复制文件后 `⌘V` 粘贴

### 3. 相机快拍、屏幕贴图与原生设置（默认 `F2` / `F3`）

<img src="docs/images/showcase-settings.png" alt="USB 相机快拍与原生设置窗口示意图" width="880" />

- **USB 相机快拍预览（`F2`）**：自动优先选择外接 USB 摄像头，支持热插拔自动重连；默认关闭水平镜像（拍摄纸质笔记、白板、电路板文字不颠倒，可在设置开启镜像）；`Space / Enter` 拍照复制，`P / T` 直接贴图
- **屏幕置顶贴图（`F3`）**：支持从截屏、相机或剪贴板创建悬浮贴图；滚轮无级缩放，`⌘ + 滚轮` 调透明度，双击复制并关闭，`⌘S` 另存为 PNG
- **原生设置与引导**：支持自定义快捷键与冲突检测、一键切换 MacBook 免 `Fn` 预设、登录自启、权限状态总览与自动避让重复授权弹窗

---

## 默认快捷键

可在菜单栏 **设置 → 快捷键** 中自由自定义，或一键切换为 MacBook 免 `Fn` 键预设（`⌥1 – ⌥4` / `⌘⇧1 – ⌘⇧4`）：

| 功能 | 默认快捷键 | MacBook 推荐预设 |
| :--- | :---: | :---: |
| 区域截屏与标注 | `F1` | `⌥1` |
| 相机预览快拍 | `F2` | `⌥2` |
| 从剪贴板贴图 | `F3` | `⌥3` |
| 录屏 / GIF（开始与停止） | `F4` | `⌥4` |

---

## 安装与首次打开

1. 前往 [Releases 最新版本](https://github.com/Uoduodihs/lanblip/releases/latest) 下载 `Lanblip-*-universal.dmg`，打开后将 `Lanblip.app` 拖入 **应用程序（Applications）** 文件夹。
2. 首次启动时会弹出欢迎引导窗口，按提示授予 **屏幕录制**（截屏/录屏必需）与 **摄像头** 权限即可。
3. **关于未公证版本提示**：开源免费版暂未加入 Apple 开发者公证计划，首次打开时若 macOS 提示「无法验证开发者」或「已损坏」，请在终端执行一次以下命令解除隔离属性后重新打开：
   ```bash
   xattr -cr /Applications/Lanblip.app
   ```

---

## 关于 GIF 引擎与可选 `ffmpeg`

Lanblip 保持极简体积，**不强制捆绑 `ffmpeg`**，内置纯 Swift 原生 GIF 导出引擎（带静态帧合并优化），开箱即用。

如果你希望在导出 GIF 时获得更高的色彩还原度与更小的文件体积（`palettegen` + `paletteuse` 动态 256 色调色板 + Bayer 抖动），可以按需安装 `ffmpeg`：

```bash
brew install ffmpeg
```

安装后无需重启，在 **设置 → 相机与录屏 → GIF 导出引擎** 中点击 **重新检测**（或手动指定本机 `ffmpeg` 路径）即可自动启用。

---

## 从源码构建

需要 Xcode / Swift 6.0+ 命令行工具（macOS 14+）：

```bash
# 构建当前架构 Release .app
./build.sh

# 构建当前架构 .app 并打包 .dmg
./build.sh --dmg

# 构建 Universal Binary (arm64 + x86_64) 并打包 .dmg
./build.sh --universal --dmg
```

构建产物位于 `build/Lanblip.app`（及可选的 `build/Lanblip-*.dmg`）。

---

## License

[MIT License](LICENSE)
