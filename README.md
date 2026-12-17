<p align="center">
  <img src="docs/images/cover.svg" width="100%" alt="PhoneMirror：在 Mac 上投屏和操控 iPhone 与 Android 手机">
</p>

<h1 align="center">PhoneMirror</h1>

<p align="center">
  <strong>仅支持 macOS 13 及以上版本</strong> · Intel 与 Apple 芯片共用一个安装包<br>
  iPhone 和 Android 是被投屏的设备。没有 Windows 或 Linux 客户端。
</p>

<p align="center">
  <a href="https://github.com/cxapython/PhoneMirror/raw/refs/heads/main/dist/PhoneMirror-0.5.10-macos-universal.dmg"><strong>下载 0.5.10 · Universal DMG · 8.9 MB</strong></a>
  &nbsp; · &nbsp; <a href="dist/PhoneMirror-0.5.10-macos-universal.dmg.sha256">SHA-256 校验文件</a>
</p>

<p align="center">
  <a href="#第一次连接">第一次连接</a> · <a href="#投屏与控制">投屏与控制</a> · <a href="#横屏游戏模式">横屏游戏模式</a> · <a href="#常见问题">常见问题</a> · <a href="#从源码构建">从源码构建</a>
</p>

在 Mac 上同时打开多台手机的画面，用鼠标操作，按 `⌥C` 复制屏幕文字，或把一段操作录成视频。设备发现、画面解码、录制和文字识别都在本机完成，不需要注册账号或部署服务器。

## 第一次连接

打开 DMG，把 **PhoneMirror.app** 拖进「应用程序」，再从那里启动。主程序和 HID 助手均包含 `arm64` 和 `x86_64` 两种架构。

> 当前安装包使用临时签名（ad hoc），未经 Apple 公证。若 macOS 阻止打开，请先确认下载来源和校验值，再到「系统设置 → 隐私与安全性」查看打开选项。

![连接方式：iPhone 通过 USB 或 AirPlay，Android 通过 USB 调试或无线 ADB，连接到运行 PhoneMirror 的 Mac](docs/images/connect.svg)

| 手机 | 用数据线连接 | 用 Wi-Fi 连接 |
| --- | --- | --- |
| **iPhone** | 解锁并信任 Mac，点「iPhone 直连…」，选择手机屏幕。仅看画面无需 Xcode。 | 连接同一 Wi-Fi，在 Mac 上点「AirPlay」，再从手机「控制中心 → 屏幕镜像」选择接收器。 |
| **Android** | 安装 Android SDK Platform-Tools 中的 `adb`，开启 USB 调试并在手机上允许连接。 | 先用 ADB 配对和连接，确认 `adb devices -l` 中状态为 `device`。 |

按 `⌘R` 刷新设备列表，双击设备或选中后按 `⌘↩` 打开投屏。关闭管理窗口后仍可从菜单栏打开设备，按 `⌘Q` 退出应用。

## 投屏与控制

| 想做什么 | 操作 |
| --- | --- |
| **同时查看多台设备** | 每台手机独立开窗，可置顶或全屏。 |
| **提取画面内容** | 截图可保存或复制到剪贴板。按 `⌥C` 识别当前画面的文字并复制。 |
| **录制操作** | 点录屏按钮开始，再点一次保存为 MOV。录屏不含声音，可另行开启「手机声音」在 Mac 上播放。 |
| **操作 Android** | 打开「允许鼠标控制」后可点击、拖动、粘贴文字和发送导航键。可选画质和 H.264 / H.265 编码。 |
| **管理设备** | 在设备详情查看日志和应用列表。Android 支持查看界面节点、安装 APK；iPhone 可选用 LiveContainer 导入 IPA。 |

### iPhone 鼠标控制

只看画面无需打开控制。要点按或滑动，请在 **USB 投屏窗口**选择控制方式，再开启「允许鼠标控制」。AirPlay 用于接收画面和声音，不提供这两种控制方式。

| 方式 | 适用场景 | 需要准备 |
| --- | --- | --- |
| **免签 HID（实验）** | 实时拖动、多点触控、横屏游戏。无需安装 WDA。 | USB 信任、开发者模式和兼容的 iOS 27 开发者服务。 |
| **WebDriverAgent（WDA）** | 常规点按、滑动、输入文字、返回主页。 | 安装 `iproxy`，连接已有 WDA；也可在「WDA 设置」中选择开发团队，由本机 Xcode 签名、安装并启动。 |

## 横屏游戏模式

**适用于 iPhone · USB · 免签 HID。** 把按键标记拖到游戏按钮上，键盘和鼠标就能在对应位置模拟触摸。

![原神预设的触点位置示意：左侧 WASD 摇杆，中间偏右为视角，右侧为技能、普攻及切换角色](docs/images/game-layout.svg)

*示意图按「原神」预设坐标绘制，不是游戏截图。按键对应的是屏幕位置，不会自动识别角色、技能或交互对象。*

1. **选对横屏方向。** 横放手机，按实际位置选择「充电口朝左」或「充电口朝右」。如果点击落在对角，切换方向即可。
2. **对齐键位。** 开启鼠标控制，点「游戏模式」。将 `WASD` 放到摇杆中心，「视角」放在空白处，其余标记对准游戏按钮。可微调摇杆半径和视角灵敏度。
3. **开始游戏。** 点「开始游戏」锁定鼠标，按 `Esc` 释放。切换全屏和窗口模式会退出游戏模式，按 `⌥G` 可再次使用已保存的布局。

| 输入 | 默认动作 | 输入 | 默认动作 |
| --- | --- | --- | --- |
| `W` `A` `S` `D` | 移动 | 移动鼠标 / 滚轮 | 转动视角 / 缩放 |
| 鼠标左键 | 普攻 | 鼠标右键或 `Shift` | 冲刺 |
| `E` / `Q` | 元素战技 / 元素爆发 | `空格` / `F` | 跳跃 / 交互 |
| `1` – `4` | 点击队伍对应位置 | `M` / `B` / `C` | 地图 / 背包 / 角色 |

键位按手机有效画面的比例保存，不含窗口黑边。只调整 Mac 窗口尺寸通常无需重新校准；游戏界面缩放、按键位置或队伍排列改变后，请重新检查触点。

## 常见问题

<details>
<summary><strong>提示「CoreDevice 屏幕流已占用」怎么办？</strong></summary>

PhoneMirror 会显示音视频流数量和检测时的最长运行时长。如果会话标识与本机近期成功连接的记录匹配，会提示可能存在未释放的旧连接。运行时间长不代表会话已经失效。

- 已在原应用结束投屏：点「重新检测」。空闲时会直接连接。
- 确认不再需要原会话：点「释放占用并重新连接」并确认。此操作会结束这台 iPhone 的**所有 CoreDevice 音视频流**，可能中断其他应用的投屏。会话变化时需要重新确认，无法识别会话时不提供强制释放。
- 关闭控制、关闭窗口或退出时，助手会尝试释放自己建立的流。若检测到其他客户端，不会自动停止全部流。

</details>

<details>
<summary><strong>设备列表为空，或者找不到工具？</strong></summary>

- iPhone 只看 USB 画面可直接使用「iPhone 直连…」。自动发现设备、截图和日志需要相应的 `libimobiledevice` 工具，应用列表另需 `ideviceinstaller`。
- Android 请确认已安装 `adb` 并在手机上允许调试。应用内置 scrcpy 服务端，不包含 ADB。
- 可在「设备工具」手动指定可执行文件路径。AirPlay 可用 macOS 系统接收器；独立接收窗口另需 UxPlay 和 GStreamer。

</details>

<details>
<summary><strong>为什么需要采集权限？哪些操作会联网？</strong></summary>

- macOS 将 USB iPhone 画面和声音视作采集源，因此会请求相机权限，播放声音时还会请求麦克风权限。AirPlay 或无线 ADB 可能需要本地网络权限。
- 截图、录屏、日志和 OCR 结果均在本机处理。Android 投屏期间会向设备临时上传 scrcpy 组件并建立 ADB 转发，结束时清理。
- 手动确认「修复免签控制」后，应用会按需从 GitHub 下载固定版本的开发者镜像并校验，向 Apple 提交设备个性化信息申请签名。使用 Xcode 自动启动 WDA 时，Xcode 可能注册设备和 App ID。

</details>

<details>
<summary><strong>如何将 IPA 导入 LiveContainer？</strong></summary>

手机需安装 LiveContainer，本机 `~/.zshrc` 需提供支持 `--udid` 的 `apps install` 函数。在「应用管理」选择「导入 IPA 到 LC…」后，仍需在手机上确认导入或替换结果。

</details>

## 从源码构建

在 **Mac** 上准备完整 Xcode、Swift 5.9 或更高版本，以及支持 Rust 2024 edition 的工具链。Python 3 仅用于打包时生成许可清单，运行应用不需要 Python。

```bash
git clone https://github.com/cxapython/PhoneMirror.git
cd PhoneMirror
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer  # 按实际路径修改
export CARGO_TARGET_DIR="$PWD/.build/coredevice"
cargo build --locked --manifest-path Helpers/PhoneHID/Cargo.toml
swift run PhoneMirror
```

### 测试与打包

```bash
swift test
cargo test --locked --manifest-path Helpers/PhoneHID/Cargo.toml --target-dir .build/coredevice

# 单独运行横屏键鼠映射测试
swift test --filter GameKeyMappingTests

# 生成 Intel 和 Apple 芯片共用的 DMG
rustup target add aarch64-apple-darwin x86_64-apple-darwin
./scripts/package-dmg.sh
(cd dist && shasum -a 256 -c PhoneMirror-0.5.10-macos-universal.dmg.sha256)
```

[键位测试](Tests/PhoneMirrorTests/GameKeyMappingTests.swift)模拟 19 种按键及鼠标输入，检查左右两种横屏方向下的触点坐标和抬起事件。测试在 Mac 上捕获 HID 数据包，**不代表已在《原神》真机中逐键验证**。需要手机或下载开发者镜像的集成测试默认跳过。

<details>
<summary><strong>项目结构与第三方组件</strong></summary>

| 目录 | 内容 |
| --- | --- |
| [Sources/PhoneMirror](Sources/PhoneMirror) | SwiftUI / AppKit 窗口、设备管理和键位编辑器 |
| [Sources/MirrorCore](Sources/MirrorCore) | 设备扫描、音视频、控制协议、OCR 与录制 |
| [Helpers/PhoneHID](Helpers/PhoneHID) | Rust USB HID 助手与开发者镜像处理 |
| [Tests](Tests) | 核心模块、键鼠输入和可选真机测试 |
| [vendor](vendor) | [scrcpy 5.0.1](vendor/scrcpy/README.md)（Apache-2.0）、[Appium WebDriverAgent 11.1.6](vendor/wda/README.md)（BSD）的原始文件、校验值与许可 |

Rust 依赖由 `Helpers/PhoneHID/Cargo.lock` 固定。安装包中的许可清单位于 `PhoneMirror.app/Contents/Resources/HID-NOTICES.txt`。

</details>
