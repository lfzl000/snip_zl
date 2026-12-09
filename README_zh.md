# SnipZL

[English](README.md) | 简体中文

一款轻量、原生、零第三方依赖的 macOS 15+ 菜单栏截图与录屏工具。

## 核心理念

- **macOS 15.0+ 原生构建**：基于 Swift 6、AppKit/SwiftUI、`ScreenCaptureKit`、`AVFoundation`、`VideoToolbox`、`Accelerate`、`ImageIO`、`CoreImage`、`Vision`、`Translation` 以及 Carbon 全局快捷键开发，零第三方依赖。
- **极致轻量与低内存占用**：纯菜单栏常驻（`LSUIElement`），任务结束即释放会话资源；`OCR` 与 `翻译` 扩展采用独立进程按需安装，闲置后自动退出，由系统完整回收 ML 内存。
- **独立运行与最小权限**：单个 `.app` 独立运行，无需安装虚拟音频驱动，也无需授予“辅助功能”权限。

## 已实现功能

- **截图、矢量标注与贴图**：多显示器瞬时冻结、普通截图与滚动截图模式一键切换、智能 Z 序窗口识别、自由框选、4× 像素放大镜（支持 HEX/RGB 色值读取及按 `C` 复制色值）、8 控制点缩放与方向键像素微调；支持可编辑矢量标注（矩形、圆形、直线、箭头、兼容中文输入法的文字、马赛克、高斯模糊、自由画笔、荧光笔、步骤编号）与撤销/重做、Retina PNG/JPEG 导出，以及置顶悬浮的截图贴图窗口。
- **手动滚动长截图**：通过 `ScreenCaptureKit` 穿透选区采集画面，结合原生 `Accelerate`（`vDSP`）拼接，支持滚动条排除、吸顶/吸底栏去重与磁盘分片缓存（零辅助功能权限），完成后可在滚动视图中直接使用完整标注工具栏进行编辑。
- **屏幕录制**：多显示器半透明实时选区/窗口/全屏录制，支持比例预设（自由比例 / 16:9 / 4:3 / 1:1）与一键复用上次选区、倒计时、不录入视频的穿透录屏边框；支持四态免驱动音频采集（静音 / 仅麦克风 / 仅系统媒体声音 / 软限幅混音或双音轨独立录制，单窗口录制时可选仅录制目标应用音频）、暂停/继续 PTS 时间戳校正、30/60 fps 与 H.264/HEVC 可选，以及防崩溃分片 MP4/MOV 硬件编码。
- **原生视频剪辑与 GIF 导出**：轻量化 `AVFoundation` 时间轴剪辑器，支持缩略图胶片条、拖拽起止区间、循环预览、视频画面裁切、直通无损 MP4/MOV 导出（裁切时自动硬件重编码）、原生 `ImageIO` GIF 导出（可选缩放比例与帧率，无需 FFmpeg）以及直接复制视频文件。
- **按需扩展（OCR 与翻译）**：独立进程 `snipzl-ocr-helper`（Apple Vision OCR）与 `snipzl-translate-helper`（macOS 原生离线 `Translation`），位于 `.app` 包外并通过 SHA-256 校验，闲置自动退出以释放全部 ML 内存；支持原位译图叠加渲染，并可选配置在线翻译接口（OpenAI 兼容接口与 DeepL API），API 密钥安全存储于 macOS 钥匙串。
- **全局快捷键与四级冲突检测**：基于 Carbon `RegisterEventHotKey` 与动态 `CopySymbolicHotKeys` 检测，支持应用内重复替换与实时状态徽章提示。

## 项目结构

- `Sources/SnipZLCore/`：核心纯逻辑模块，包含数据模型、临时会话管理 `SessionManager`、Mach 内存监控 `MemoryFootprintMonitor`、四级快捷键冲突检测 `HotkeyConflictDetector`、Carbon `GlobalHotkeyManager`、`AnnotationStore`/`AnnotationRenderer`、`ScrollStitcher`、`AudioSampleMixer`、`VideoTrimExporter`、`ExtensionManager`/`ExtensionIPCClient`、`OnlineTranslation` 与 `TranslatedImageRenderer`。
- `Sources/SnipZL/`：macOS 菜单栏主应用、设置界面，以及截图/滚动截图/贴图/录屏/视频剪辑/OCR 与翻译交互控制器。
- `Sources/SnipZLOCRHelper/`：独立进程 Vision OCR 扩展可执行程序。
- `Sources/SnipZLTranslateHelper/`：独立进程原生离线翻译扩展可执行程序。
- `Tests/SnipZLCoreTests/`：基于 Swift Testing 的单元测试套件。
- `scripts/bundle.sh`：构建并签名独立的 `build/SnipZL.app`。
- `scripts/package-extensions.sh`：构建签名后的扩展程序并在 `build/extensions/` 生成 SHA-256 清单。
- `scripts/package-release.sh`：将主应用与配套扩展打包为 `build/SnipZL.zip`。

## 构建、测试与运行

```bash
# 运行全部单元测试
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test

# 构建签名后的主应用、配套扩展与发布压缩包
./scripts/package-release.sh

# 启动菜单栏应用
open build/SnipZL.app
```

请将解压后的 `extensions/` 目录与 `SnipZL.app` 放在同一级目录下，以便应用首次使用时自动发现扩展程序。应用会先校验每个扩展文件，再安装到 `Application Support` 目录；如果文件被分开存放，可在 **设置 → 扩展与资源** 中手动选择清单文件。

如需远程分发，请将 `extensions-manifest.json` 和两个扩展可执行文件托管在同一目录下，并在设置中配置清单 URL，同时使用相同的签名证书对主应用和扩展进行签名。若 HTTP 服务器支持字节范围请求（Range），扩展下载中断后可从上次已保存的字节处断点续传。
