# PhoneMirror

在 Mac 上查看和操作 iPhone、Android 手机。通过 USB 连接，双击设备打开独立投屏窗口。设备发现、画面解码、录制和文字识别都在本机完成，无需部署后台服务或注册账号。

**[下载 PhoneMirror 0.5.10 · macOS 通用版](https://github.com/cxapython/PhoneMirror/raw/refs/heads/main/dist/PhoneMirror-0.5.10-macos-universal.dmg)** · [SHA-256 校验文件](dist/PhoneMirror-0.5.10-macos-universal.dmg.sha256)

| 系统 | 处理器 | 安装包 |
| --- | --- | --- |
| macOS 13 或更高版本 | Intel `x86_64`、Apple 芯片 `arm64` | 同一个 DMG，主程序和 HID 助手均为 Universal 2 |

打开 DMG，将 **PhoneMirror.app** 拖入「应用程序」后启动。此版本使用本地临时签名（ad hoc），未经 Apple 公证。若 macOS 阻止打开，请先确认下载来源和校验值，再到「系统设置 → 隐私与安全性」查看打开选项。

## 第一次连接

| 连接方式 | 操作 | 依赖 |
| --- | --- | --- |
| iPhone · USB | 解锁手机，用数据线连接并信任 Mac，点「iPhone 直连…」选择屏幕 | 仅看画面不需要安装 Xcode 或其他工具 |
| Android · USB | 开启 USB 调试，在手机上允许本机调试，按 `⌘R` 刷新并双击设备 | 需自行安装 Android SDK Platform-Tools 中的 `adb`；已内置 scrcpy 服务端 |
| Android · Wi-Fi | 用 ADB 完成无线配对和连接后刷新设备列表 | 需在 `adb devices -l` 中显示为 `device` |
| iPhone · AirPlay | Mac 和手机接入同一 Wi-Fi，点「AirPlay」，再从手机控制中心选择「屏幕镜像」 | 可用系统接收器；独立接收窗口另需 UxPlay 和 GStreamer |

USB iPhone 投屏需要 macOS 的相机权限；播放手机声音时还需要麦克风权限。它们用于采集所选手机的画面和声音。AirPlay 或无线 ADB 可能请求本地网络访问权限。

在「设备工具」中可指定工具路径。要让 iPhone 自动出现在设备列表中，可安装 `libimobiledevice`；应用列表另需 `ideviceinstaller`。这些工具不影响「iPhone 直连…」。

## 投屏与控制

- **多设备：** 每台手机独立开窗。按 `⌘R` 刷新，`⌘↩` 打开所选设备。关闭管理窗口后仍可从菜单栏进入，`⌘Q` 退出并结束投屏。
- **画面：** 可截图、用 `⌥C` 识别并复制屏幕文字，或录制无声 MOV。手机声音可单独开启播放。
- **Android：** 可切换画质和编码，开启手动控制后可点击、拖动、发送导航键和粘贴文字。设备详情提供界面节点、日志和 APK 安装。
- **iPhone：** 只看画面无需开启控制。需要点按、滑动时，在 USB 投屏窗口选择以下一种方式，再打开鼠标控制。

| iPhone 控制方式 | 准备条件 |
| --- | --- |
| 免签 HID（实验） | 需要 USB 信任、开发者模式，以及兼容的 iOS 27 开发者服务。使用内置 `phone-hid`，无需安装 WDA。支持竖屏和两个横屏方向。 |
| WebDriverAgent（WDA） | 需要 `iproxy`。可连接已运行的 WDA；也可在「WDA 设置」选择本机 Xcode 和开发团队，让 Xcode 签名、安装并启动 WDA。 |

### 提示「CoreDevice 屏幕流已占用」怎么办？

打开免签 HID 时，PhoneMirror 会检查这台 iPhone 上的 CoreDevice 会话，并显示音视频流数量和检测时的最长运行时长。如果会话标识与本机近期成功连接的记录匹配，会提示可能存在未释放的旧连接。时长本身不能证明会话已失效。

- 已在原应用结束投屏：点「重新检测」。如果已空闲，会直接连接，不会强制结束任何会话。
- 确认不再需要现有会话：点「释放占用并重新连接」，在弹窗中确认。此操作会结束这台 iPhone 的**所有 CoreDevice 音视频流**，可能中断其他应用的投屏。会话发生变化时需要重新确认；无法识别会话时不提供强制释放。
- 关闭控制、关闭窗口或退出时，助手会尝试释放自己建立的流。若检测到其他客户端，不会自动停止全部流。

### 横屏游戏模式

1. 将 iPhone 横放，在 USB 投屏窗口选「免签 HID」，按实际位置选择「充电口朝左」或「充电口朝右」。如果点击落在对角，切换方向即可。
2. 开启鼠标控制，点「游戏模式」。以「原神」预设为起点，把键位标记拖到游戏按钮上，把「视角」放在空白区域。灵敏度和摇杆半径可以单独调整。
3. 点「开始游戏」锁定鼠标。下次按 `⌥G` 直接载入已保存的布局；按 `Esc` 释放鼠标。

| 输入 | 默认映射 |
| --- | --- |
| `W` `A` `S` `D` · 鼠标移动 | 摇杆移动 · 转动视角 |
| 鼠标左键 · 右键或 `Shift` · 空格 | 普攻 · 冲刺 · 跳跃 |
| `E` · `Q` · `F` | 战技 · 爆发 · 交互 |
| `1` – `4` · `M` · `B` · `C` | 切换角色 · 地图 · 背包 · 角色 |

键位模拟的是屏幕触点。分辨率、游戏 UI 缩放或按钮位置改变后，请重新对齐布局。

## 数据与可选组件

- 截图、录屏、设备日志和 OCR 结果在本机处理。Android 投屏期间会向设备临时上传 scrcpy 组件并建立 ADB 转发，结束时清理。
- 手动确认「修复免签控制」后，应用会按需从 GitHub 下载固定版本的开发者镜像并校验，向 Apple 提交设备个性化信息申请签名。使用 Xcode 自动启动 WDA 时，Xcode 可能注册设备和 App ID。
- 可选的 IPA 导入需要手机上的 LiveContainer 和本机 `~/.zshrc` 中支持 `--udid` 的 `apps install` 函数。打开导入界面后，仍需在手机上确认结果。

## 从源码构建

使用完整 Xcode、Swift 5.9 或更高版本、支持 Rust 2024 edition 的工具链及 Python 3。Python 仅用于打包时生成第三方许可清单，运行应用不需要 Python。

```bash
git clone https://github.com/cxapython/PhoneMirror.git
cd PhoneMirror
# 如 Xcode 安装在其他位置，请相应调整路径
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
rustup target add aarch64-apple-darwin x86_64-apple-darwin

# 开发版：构建本机 HID 助手和 Swift 应用
export CARGO_TARGET_DIR="$PWD/.build/coredevice"
cargo build --locked --manifest-path Helpers/PhoneHID/Cargo.toml
swift run PhoneMirror
```

测试和生成通用安装包：

```bash
swift test
cargo test --locked --manifest-path Helpers/PhoneHID/Cargo.toml --target-dir .build/coredevice
./scripts/package-dmg.sh
(cd dist && shasum -a 256 -c PhoneMirror-0.5.10-macos-universal.dmg.sha256)
```

默认跳过需要真机和下载开发者镜像的集成测试。打包脚本分别编译两个架构，用 `lipo` 合并主程序和 HID 助手，检查架构、签名及镜像完整性，输出到 `dist/`。

## 代码与第三方组件

| 目录 | 内容 |
| --- | --- |
| `Sources/PhoneMirror` | SwiftUI / AppKit 窗口、设备管理、游戏键位编辑器 |
| `Sources/MirrorCore` | 设备扫描、音视频、控制协议、OCR 与录制 |
| `Helpers/PhoneHID` | Rust USB HID 助手与开发者镜像处理 |
| `Tests/MirrorCoreTests` | Swift 单元测试与可选集成测试 |
| `vendor/` | [scrcpy 5.0.1](vendor/scrcpy/README.md)（Apache-2.0）、[Appium WebDriverAgent 11.1.6](vendor/wda/README.md)（BSD）的原始文件、校验值与许可 |

Rust 依赖由 `Helpers/PhoneHID/Cargo.lock` 固定，许可清单位于安装包内的 `PhoneMirror.app/Contents/Resources/HID-NOTICES.txt`。
