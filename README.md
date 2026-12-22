<p align="center">
  <strong>English</strong> | <a href="README.zh-CN.md">简体中文</a><br><br>
  <img src="docs/images/cover.en.svg" width="100%" alt="PhoneMirror: mirror and control iPhone and Android devices from a Mac">
</p>

<h1 align="center">PhoneMirror</h1>

<p align="center">
  <strong>macOS 13 or later</strong> · One installer for Intel and Apple silicon<br>
  Mirror an iPhone or Android phone to your Mac. There is no Windows or Linux client.
</p>

<p align="center">
  <a href="https://github.com/cxapython/PhoneMirror/raw/refs/heads/main/dist/PhoneMirror-0.5.20-macos-universal.dmg"><strong>Download 0.5.20 · Universal DMG</strong></a>
  <br>SHA-256: <code>4dff1d203dc37aaeee66dfd6fac00fbb26379fe8171a27941e3831e628f31cdc</code>
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> · <a href="#audio">Audio</a> · <a href="#iphone-setup">iPhone</a> · <a href="#android-setup">Android</a> · <a href="#mirroring-and-controls">Controls</a> · <a href="#two-way-text-clipboard">Clipboard</a> · <a href="#landscape-game-mode">Game mode</a> · <a href="#faq">FAQ</a> · <a href="#build-from-source">Build from source</a>
</p>

Open several phones side by side on your Mac. Use your mouse to control each phone, press `⌥C` to copy text from the screen, or record a session as a video. Device discovery, video decoding, recording, and text recognition all run locally. No account or server is required.

> **0.5.20** · The redesigned device manager puts common actions under each device name. The new [keymap editor](#editing-and-managing-scripts) works on both iPhone and Android. Start with a blank layout or the Genshin Impact preset, save multiple scripts, and share them as JSON.

> **0.5.19** · Wireless iPhone mirroring now follows landscape flips. The [Genshin Impact preset](#genshin-impact-preset) has been updated, and you can hide unused bindings on either platform.

> **0.5.18** · Android gained [landscape game mode](#landscape-game-mode), per-game layouts, and phone brightness controls. MOV recordings can include audio from Android or a USB-connected iPhone when the window receives an audio stream.

## Quick start

Open the DMG, drag **PhoneMirror.app** to **Applications**, and launch it from there. Both the app and its HID helper include `arm64` and `x86_64` binaries.

> The current build is ad hoc signed and has not been notarized by Apple. If macOS blocks it, verify the download source and checksum first, then check **System Settings → Privacy & Security** for the option to open it.

![Connect an iPhone over USB or AirPlay, or an Android phone over USB debugging or wireless ADB, to a Mac running PhoneMirror](docs/images/connect.en.svg)

The app uses Chinese labels. This guide includes the original labels for key controls so you can find them in the app.

| Phone | USB | Wi-Fi |
| --- | --- | --- |
| **iPhone** | Unlock the phone and trust the Mac. Choose **Connect iPhone → Direct iPhone Connection** (连接 iPhone → iPhone 直连…) and select the phone screen. Viewing alone does not require Xcode. | For keyboard and mouse input, choose **Wi-Fi Mirroring & Control** (Wi-Fi 投屏与控制…) and set up over USB first. For video and audio only, choose **AirPlay**. |
| **Android** | Enable USB debugging, connect the cable, and approve the connection on the phone. If ADB is missing, follow the installation prompt. | Choose **Connect Android** (连接 Android). Scan a QR code, enter a six-digit pairing code, or switch from USB to Wi-Fi. |

Search or filter phones under **My Devices** (我的设备) in the sidebar. Press `⌘R` to refresh. Double-click a device, click **Start Mirroring** (开始投屏) on the right, or press `⌘↩`. After closing the device manager, you can still open devices from the menu bar. Press `⌘Q` to quit.

## Audio

Since **0.5.17**, direct connections that support audio forwarding try to play phone audio as soon as video appears. Mouse control is not required.

| Connection | While mirroring | When you close the last window normally |
| --- | --- | --- |
| **Android 11+ · USB or Wi-Fi** | Defaults to Mac only. Press `⌥M` to toggle playback. | Requests a pause, then sets media volume to zero. Ringer and alarm volumes are unchanged. |
| **iPhone · USB, automatic bitrate** | Plays on the Mac by default. Grant microphone access on first use. | Tries to pause if HID control is active. View-only and WDA modes do not send a pause command. |
| **iPhone · Wi-Fi** | Mac only by default, or phone and Mac. Recordings are video only. | Tries to return the volume to about half if lowered automatically. |
| **iPhone · USB CoreDevice** | Phone Audio controls playback on the Mac. Recordings are video only. | Tries to pause if HID control is active. |
| **iPhone · AirPlay** | Receives video and audio. | The iPhone manages playback. |

**iPhone Wi-Fi output**: The speaker menu next to Phone Audio saves the route per device. Mac Only waits at least three seconds for audible playback and sends 20 HID volume-down presses, independently of mouse control. Switching to Phone and Mac, disabling playback or closing normally tries to raise the volume by 10 steps. The original level cannot be read: even a previously silent phone may become audible. A lost connection can prevent restoration. Using PhoneMirror's volume keys cancels the current adjustment.

**Android 13 over Wi-Fi:** On a physical phone, mirroring started in Mac-only mode. Closing the window set media volume to zero without changing ringer or alarm volumes. Mac playback worked again after reconnecting.

**iPhone over USB:** In a separate capture test, the Mac played music from the phone and the five-second MOV contained audible stereo AAC at 48 kHz. Music paused when capture ended. HID was not connected in that test; the HID pause-on-close command has only been tested in simulation.

## iPhone setup

### Wi-Fi mirroring and control (experimental)

Requires Developer Mode and compatible iOS 27 developer services. **Keep the cable connected for initial setup. Unplug it to test Wi-Fi.**

1. Unlock your iPhone, connect it by USB, and trust the Mac. Choose **连接 iPhone → Wi-Fi 投屏与控制…**. If the phone is missing, click **Find Connected Devices** (查找直连设备).
2. Select the phone and choose **Configure Wireless → Pair and Enable** (配置无线 → 配对并启用). After confirmation, PhoneMirror pairs over USB, enables wireless debugging, and saves the pairing record in the Mac keychain.
3. Once setup finishes, close the USB mirror window and unplug the cable. Connect both devices to the same local network and grant PhoneMirror local network access. Guest networks and Wi-Fi client isolation can block discovery.
4. Under **Configured iPhones** (已配置的 iPhone), click **Wireless Mirroring** (无线投屏). A saved phone is not necessarily online. Once video appears, enable **Allow Mouse Control** (允许鼠标控制) and direct typing as needed. A failed wireless connection does not fall back to USB.

**Forget** (忘记) only removes the local pairing record. To turn off wireless debugging on the phone, reconnect the cable and choose **Disable Wireless Debugging** (关闭无线调试). This also affects other developer tools.

For video and audio only, click **AirPlay** on the Mac, then select the receiver in **Control Center → Screen Mirroring** on the iPhone. AirPlay does not support keyboard or mouse input.

### Files and video quality

| Where | What to do |
| --- | --- |
| **USB mirror window** | Drag regular files from Finder, select an app that supports File Sharing, and confirm. Files go into the app's `Documents` directory. The transfer stops on a name conflict. For IPA files, use the LiveContainer import option in App Management. |
| **Toolbar → Quality** (画质) | Save a maximum long edge, frame rate limit, and bitrate per device. The Mac scales video proportionally and caps the display frame rate. The bitrate sets the local recording target and is also requested from the phone, which may ignore it. Saving reconnects the session. |

Wi-Fi and USB with a nonzero bitrate use CoreDevice. Phone Audio and direct typing (`⌥K`, `Esc` to exit) work independently of mouse control. With HID mouse control enabled, use the system menu or `⌥↑` / `⌥↓` to adjust the phone volume. To record audio, use native USB with **Automatic** (自动) bitrate.

> **On-device checks:** USB tests covered CoreDevice video reception, decoding, scaling, and discovery of apps that support File Sharing. With the cable unplugged on iOS 27.2.1, tests covered Wi-Fi mirroring and reconnection, HID taps and drags, two-way automatic text sync, and screen dimming. File writes and some system shortcuts still need verification.

## Android setup

On first launch, PhoneMirror looks for `adb`. If it is missing, review and accept the Android SDK license, then click **Download and Install ADB** (自动下载并安装 ADB). PhoneMirror downloads Platform-Tools 37.0.0 from Google, verifies the SHA-256 checksum and version, and installs it in `~/Library/Application Support/PhoneMirror/platform-tools-37.0.0` without changing your system `PATH`. You can return to this setup under **Connect Android** (连接 Android).

### Wireless connections

Connect both devices to the same Wi-Fi network. On Android 11 or later, open **Developer options → Wireless debugging** on the phone. No USB cable is required for pairing. Enter manual addresses as `IPv4:port`.

| Method | Steps |
| --- | --- |
| **QR code** | Open **Scan to Pair** (扫码配对) on the Mac. On the phone, choose **Pair device with QR code** and scan it. If discovery takes longer than 90 seconds, refresh the code or use a six-digit code. |
| **Six-digit code** | Tap **Pair device with pairing code** on the phone. Enter the address, port, and six digits from the **pairing dialog** on the Mac, then click **Pair and Connect** (配对并连接). |
| **Already paired** | If the phone does not connect automatically, choose **Connect** (连接) and enter the IP address and port from the **main Wireless debugging screen**. This port usually differs from the pairing port. |
| **USB → Wi-Fi** | Select an authorized USB phone, then choose **连接 Android → USB → Wi-Fi**. Confirming restarts ADB and interrupts mirroring. Wait for device verification before unplugging and starting a new session. |

> Switching from USB makes the phone listen on TCP port 5555 on the local network. Use this only on trusted networks. When finished, reconnect the cable and click **Switch Back to USB** (切回 USB) on the same page. If QR discovery fails, check local network access on the Mac and whether the router allows devices to reach one another.

### Apps, files, and device settings

| Where | What you can do |
| --- | --- |
| **Device details → App Management** (应用管理) | Search by app or package name and filter to launchable apps. Launch on the phone's main display (手机启动) or open a separate window (独立窗口) on a virtual display while continuing to mirror the main screen. |
| **Mirror window** | Drag files from Finder and confirm to upload them to `Download`. Drop a single `.apk` to choose between uploading and installing it. Installation may update an existing app. |
| **Device details → File Manager** (文件管理) | Browse `/sdcard`, search the current directory, create folders, rename items, and upload or download files. Dropping files here only uploads to the current folder and never overwrites existing items. Only files and empty folders can be deleted. Deletion bypasses the Trash. |
| **Sliders next to Quality** | Save a preset or set the maximum long edge (320–3840 px), frame rate (1–120 FPS), and bitrate (1–80 Mbps) per phone. PhoneMirror detects H.264 and H.265 encoders. **Use Recommended** (使用推荐) favors hardware encoding. |
| **Pencil next to the device name / Toolbar → Device History** (历史设备) | Set a local nickname or browse the last 50 devices. Reconnect an offline phone using its saved address, updating the port if needed. Forgetting an offline phone removes its history, nickname, and Android quality settings, but does not revoke ADB authorization on the phone. |
| **Device details → Permission Diagnostics** (权限诊断) | Check reported input and installation permissions. On Xiaomi, Redmi, and POCO phones, also check **USB debugging (Security settings)** and **Install via USB**. Verify manufacturer-specific switches on the phone. |

Some apps cannot use a virtual display or may move the current task into the separate window. Closing that window may end the task. Actual video quality depends on the phone and network. Saving changes reconnects the window, so enable control again afterward. If the selected encoder fails to start, PhoneMirror tries the default H.264 encoder.

### Android keyboard and system controls

In the mirror window, enable **Allow Mouse Control** (允许鼠标控制) and open **Keys** (按键). In full screen, use the floating button. Shortcuts apply only to the active mirror window and do not intercept input in other Mac apps.

| Action | Shortcut | Notes |
| --- | --- | --- |
| Direct typing | `⌥K` | Click a text field first. Type English letters, numbers, and ASCII punctuation without changing the clipboard. Return, Backspace, Tab, arrows, and Shift selection work. Use `⌘V` for Chinese or emoji. Press `Esc` or switch windows to stop typing. |
| Undo / redo | `⌘Z` / `⇧⌘Z` | Sends the command to the current Android app if its editor supports it. |
| Back / recent apps | `⌥←` / `⌥S` | Also available in the navigation bar at the bottom of the window. |
| Notifications / Quick Settings | `⌥N` / `⌥Q` | Choose **Collapse Panels** (收起面板) in the Keys menu to close them. |
| Rotate screen | `⌥R` | Requests a change between portrait and landscape. Apps with a locked orientation may ignore it. |
| Wake / power button | `⌥U` / `⌥L` | Waking does not unlock the phone. Power toggles the current state. Sleep (休眠) is also available separately. |
| Phone brightness | **按键 → 手机亮度** | In the main display window, select one of six levels from 5% to 100%. This changes the phone's system brightness, not the Mac image. It persists after quitting, though auto-brightness may adjust it again. |
| Mirror with phone screen off | `⌥D` | Requests that the phone turn off its physical display while the Mac keeps showing video. Press again to restore it. PhoneMirror also tries to restore it when control or the connection ends. If needed, press the phone's power button. |
| Volume / phone audio | `⌥↑`, `⌥↓` / `⌥M` | The arrows adjust phone volume. `⌥M` toggles Mac playback without requiring mouse control. |

**Play on both devices:** On Android 13 or later, turn off **Phone Audio** (手机声音), click the adjacent speaker icon, choose **Phone and Mac** (手机和 Mac), then turn audio back on. Each phone forwards one audio stream. Some apps block audio sharing.

**Prevent unexpected speaker playback:** When you quit PhoneMirror or close the last window for a phone normally, PhoneMirror requests a pause, waits for audio to return to the phone, sets media volume to zero, and checks the result. Changing quality, rotating the screen, or closing one of several windows does not mute the phone. An abrupt disconnect, an ignored pause request, or a rejected volume change may still leave the speaker playing.

**Unexpected USB disconnect:** The main mirror window waits about 30 seconds for the same phone. Reconnect and authorize it to resume video. The window keeps its audio setting but does not restart control, direct typing, or recording. Click **Stop Waiting** (停止等待) to cancel. Separate app windows do not relaunch apps or offer screen-off, rotation, power, or system panel controls.

## Mirroring and controls

| Task | How |
| --- | --- |
| **View multiple devices** | Each phone opens in its own window. Pin it above other windows or switch to full screen. |
| **Capture screen content** | Save a screenshot or copy it to the clipboard. Press `⌥C` to recognize and copy text from the current frame. |
| **Record a session** | Click Record to start, then click it again to save a MOV. If the window supports audio recording and receives phone audio, **Include Phone Audio** (同时录制手机声音) is checked by default in the save dialog. Uncheck it for video only. |
| **Control Android** | Enable **Allow Mouse Control** to tap, drag, type, paste, and send navigation keys. Choose video quality and H.264 or H.265 encoding. |
| **Manage devices** | Open device details for logs and installed apps. On Android, inspect UI nodes or install APKs. On iPhone, optionally import IPAs through LiveContainer. |

### Two-way text clipboard

Enable **Allow Mouse Control** in the mirror window and click **Text Clipboard** (文本剪贴板) in the toolbar. Use HID (免签 HID) on iPhone or USB or wireless ADB on Android. Manual transfers work without automatic sync or direct typing.

| Task | In the mirror window |
| --- | --- |
| Copy from phone to Mac | Select text on the phone and press `⌘C`. If you already tapped Copy on the phone, choose **Get Phone Clipboard Text** (取回手机剪贴板文本). |
| Cut from phone to Mac | Select text in an editable field and press `⌘X`. |
| Paste from Mac to phone | Copy text on the Mac, click a phone text field, and press `⌘V` or `⌥V`. |
| Select all on the phone | Click a phone text field and press `⌘A`. |

**Automatic sync is off by default.** Choose Mac → Phone, Phone → Mac, or two-way sync. Only newly copied text is synced; it is not typed at the cursor. Only one phone can sync at a time. Switching phones disables sync for the previous one. Re-enable sync after disconnecting control.

Transfers support plain text, including Chinese, line breaks, and emoji. The UTF-8 limit per transfer is 8 KiB on iPhone and 4 KiB on Android. If the target app does not support copy or cut, you may receive the previous clipboard contents. Android copy, cut, and paste keys require Android 7 or later. For text you cannot select, press `⌥C` to copy it using OCR.

### Ghost mode and opacity

In an **iPhone or Android mirror window**, click **Window Settings** (窗口设置) next to the pin. Settings are per device. Video stays live, and opacity does not affect screenshots or recordings.

| Action | Shortcut | Effect |
| --- | --- | --- |
| Ghost mode | `⌥H` | Pins the window and passes mouse input to the app below. Uses 65% opacity by default or keeps your lower setting. Press again to restore the previous pin and opacity settings. |
| Adjust opacity | `⌥+` / `⌥-` | In a normal window, adjust by 5% per step or use the 20–100% slider. Changing opacity alone leaves phone controls active. |
| Click-through | `⌥P` | Passes clicks and scrolling through the window without changing pinning or opacity. Press again to exit. |
| Reset | `⌥0` | Turns off click-through, ghost mode, and pinning. Restores the title bar and 100% opacity. |

The panel also lets you hide the title bar separately. Appearance settings are suspended in full screen. In game mode, press `Esc` to release the mouse first. Entering click-through stops direct typing and releases active touches.

**Can't click the window?** Choose **Restore All Mirror Windows** (恢复所有投屏窗口) from the PhoneMirror menu bar icon, or reopen the device from the device list. If multiple windows are click-through, the exit shortcut restores the window that most recently entered that mode first.

### iPhone mouse control

Leave control off to watch only. To tap or swipe, enable **Allow Mouse Control**. Native USB tries HID first. WDA Settings appears only for unsupported iOS versions or after a failed HID connection. Retry HID by enabling control again, or connect explicitly from WDA Settings. Wireless mirroring always uses HID. AirPlay receives video and audio only.

| Method | Best for | Requirements |
| --- | --- | --- |
| **HID without app signing** (免签 HID, experimental) | Real-time dragging, multitouch, and landscape games. No WDA installation needed. | Trust the Mac over USB, enable Developer Mode, and use compatible iOS 27 developer services. |
| **WebDriverAgent (WDA)** | Taps, swipes, text entry, and returning to the Home Screen. | Install `iproxy` and connect to an existing WDA, or select a development team in **WDA Settings** (WDA 设置) for Xcode to sign, install, and launch it locally. |

### iPhone HID shortcuts

Enable **Allow Mouse Control** in HID mode. The keyboard, clipboard, and brightness buttons sit to the right of Record. They affect only the phone in the current window.

| Action | Shortcut | How it works |
| --- | --- | --- |
| **Wake / lock** | `⌥L` | Acts like a short press of the power button. It does not unlock the phone. |
| **Toggle onscreen keyboard** | `⌘K` | Click a phone text field first. Toggling the keyboard also enables direct typing. |
| **System actions** | Toolbar menu | Go Home or swipe down from the top edge to open Notification Center or Control Center. Some apps intercept edge gestures. |
| **Detect landscape orientation** | On by default | Follows the iPhone interface without forcing rotation. On a 180° landscape flip, PhoneMirror releases existing touches before remapping them. |
| **Direct typing** | `⌥K` | Click a phone text field, then enable typing. The iPhone interprets keys using its hardware keyboard layout and input method. Press `Esc`, switch windows, or enter game mode to stop. |
| **Two-way text clipboard** | `⌘C` / `⌘X` / `⌘V` / `⌘A` | [Transfer text manually or enable automatic sync](#two-way-text-clipboard). |
| **Dim phone** | `⌥D` | Dims the physical screen only, not the mirror or recording. Press again to raise brightness by four steps. PhoneMirror also tries to brighten the screen on a normal control disconnect, but cannot restore the exact original level. |

> These controls depend on the developer services available on your phone. Pasting requires the iPhone clipboard service and permission from the target app. Confirm on the phone if prompted. If an unexpected disconnect leaves the screen dim, adjust brightness in Control Center.

Since 0.5.19, HID shortcuts press Command before sending the letter to reduce accidental typing during copy, paste, and Select All.

## Landscape game mode

**Available on Android over USB or Wi-Fi and on iPhone with HID control.** Drag key markers onto in-game buttons. Keyboard and mouse input then simulates touches at those positions.

[![Genshin Impact on iPhone with the default PhoneMirror layout: WASD on the left, camera, attack, skills, and character selection on the right](docs/images/genshin-iphone-keymap.jpg)](docs/images/genshin-iphone-keymap.jpg)

*Genshin Impact on an iPhone with the default PhoneMirror 0.5.19 layout. Click the image to enlarge it.*

<details>
<summary>View the general keymap diagram</summary>

![Landscape controls with movement on the left and camera, combat, and character selection on the right](docs/images/game-layout.en.svg)

</details>

Bindings use fixed screen positions. They do not detect characters, skills, or nearby objects. Check that the markers line up with your game's controls before playing.

1. **Switch to landscape.** On Android, open the game in landscape first. iPhone orientation is detected automatically. A temporary orientation (暂用) uses the last known landscape direction, initially with the charging port on the right. If taps land diagonally opposite the target, manually select port left (充电口朝左) or port right (充电口朝右).
2. **Choose a script.** Enable mouse control and click **Game Mode** (游戏模式). Select a saved layout under **Scripts** (脚本), or choose **Manage Scripts → New Blank Script** (管理脚本 → 新建空白脚本). Blank scripts have no active bindings. To copy your current layout, choose **Save as New Script** (另存为新脚本).
3. **Place a binding.** Click an empty spot on the screen. When a yellow question mark appears, press a key or click the left, right, middle, or side mouse button inside the image. Drag the marker onto a game button. Holding the key keeps the touch down; releasing it lifts the touch.
4. **Start playing.** Click **Start Game** (开始游戏) to capture the mouse. Press `Esc` to release it. Switching between full screen and windowed mode exits game mode. Press `⌥G` to return with your saved script.

### Editing and managing scripts

- **Rebind or remove:** Click a marker and press a new key. Press `Esc` to cancel. Right-click to hide or delete a marker. Hiding disables the binding but keeps its position. Re-enable it under **Show Bindings** (显示键位). Deleting removes the position too.
- **Resolve conflicts:** If a key is taken, the original layout stays intact. Press a different key, or hide, rebind, or delete the original marker first. Re-enabling a hidden binding also checks for conflicts.
- **Movement and camera:** Under **Joystick and Camera** (摇杆与视角), enable either control and adjust radius and sensitivity. If camera movement is reversed, toggle **Match Swipe to Mouse Direction** (滑动方向与鼠标一致). This setting is saved per script. Drag `WASD` to the joystick center and the camera marker (视角) to an empty area. The joystick reserves `W`, `A`, `S`, and `D` while enabled. Disable it to bind them individually.
- **Save and switch:** Click **Save and Close** (保存并关闭) to finish editing. Switching scripts or starting a game also saves changes. Rename or delete custom scripts under **Manage Scripts**. Older layouts retain their positions, hidden bindings, and settings.
- **Import and export:** Choose **Manage Scripts → Export JSON** (导出 JSON) to save the current script. Use **Import JSON** (导入 JSON) on another device or in another game. Duplicate names get a number instead of overwriting an existing script. Files contain only a name, bindings, positions, visibility, and joystick and camera settings. They do not execute code. Each script supports up to 64 regular bindings and a file size of 256 KiB.

### Genshin Impact preset

The iPhone preset shows three character slots (`1`, `2`, `3`) by default. Enable `4` under **Show Bindings** if needed. The `⇧/右键` marker means Shift and right-click both trigger sprint. Rebinding this marker replaces both inputs with the new one.

| Input | Default action | Input | Default action |
| --- | --- | --- | --- |
| `W` `A` `S` `D` | Move | Mouse movement / scroll wheel | Rotate camera / zoom |
| Left-click | Normal attack | Right-click or `Shift` | Sprint |
| `E` / `Q` | Elemental Skill / Elemental Burst | `Space` / `F` | Jump / interact |
| `1` – `4` | Tap the corresponding party slot | `M` / `B` / `C` | Map / inventory / character |

### Genshin Impact tests on iPhone

iOS 27.2.1 · Direct Wi-Fi · HID · 2656 × 1216. Simulated keyboard and mouse events on the Mac drove a physical iPhone. Results were checked against the game screen.

| Test | Observed result |
| --- | --- |
| Movement and combat | `WASD` moved in all four directions. `Shift` sprinted, Space jumped, left-click attacked, `E` used the skill, and `Q` triggered the burst. |
| Camera and combined actions | The mouse rotated the camera in all directions. Scrolling zoomed in and out. Moving forward, turning, and attacking worked together. |
| Characters, gathering, and menus | `1` / `2` / `3` switched characters, `F` collected items, and `M` / `B` / `C` opened the map, inventory, and character screen. |
| Landscape flip | A single view-only session detected a switch from port right to port left without a resolution change. Touch input was verified separately in both orientations. |

**Still seeing an old layout after updating?** Updates do not overwrite saved layouts. To keep your edits, first choose **管理脚本 → 另存为新脚本**. Then select the built-in Genshin Impact script (原神（内置）) and choose **管理脚本 → 恢复《原神》预设** to restore the current platform's default bindings and settings. You cannot rename or delete the built-in preset.

**Game still upside down after rotating the phone?** PhoneMirror follows the iOS interface, not the phone's physical orientation. Disable Portrait Orientation Lock in Control Center and check that the game itself rotates. CoreDevice also follows interface orientation in view-only mode.

### Saved layouts and window resizing

When you enter game mode on Android, PhoneMirror reads the foreground package name and stores layouts per device and app. Separate windows use the package name from launch. If the app cannot be identified, the device's main display layout is used. After switching games, press `Esc` and re-enter game mode. Use **Manage Scripts** to keep multiple layouts for one game. In full screen, open game mode from the floating button. Game mode temporarily disables edge cropping.

Up to five simultaneous touches let you move, turn, and attack together. Switching away from the window, disabling control, or reconnecting the video ends active input. Positions are saved relative to the phone image, excluding letterboxing. Resizing the Mac window usually needs no recalibration. Check the markers again after changing the game's UI scale, button positions, or party order.

## FAQ

<details>
<summary><strong>Why do I see video but hear no sound on the Mac?</strong></summary>

1. Play something audible on the phone. Check the Mac's output device and volume. Before recording, confirm that you hear phone audio in this window and select **Include Phone Audio** in the save dialog.
2. **Android:** Check **Phone Audio** (手机声音) and other windows for the same phone. If dual playback only produces sound on the phone, switch to **Mac Only** (仅 Mac) and try again.
3. **iPhone:** Connect by USB, set bitrate to **Automatic**, allow PhoneMirror in **System Settings → Privacy & Security → Microphone**, and enable **Phone Audio**. For wireless audio, enable Phone Audio in the Wi-Fi mirror window or use AirPlay.

</details>

<details>
<summary><strong>What if the CoreDevice screen stream is in use?</strong></summary>

For Wi-Fi and USB mirroring at a fixed bitrate, the mirror window shows the recovery options. You do not need a cable to release a Wi-Fi session. PhoneMirror reports the number of audio and video streams and the longest running time at detection. If a session ID matches a recent successful connection on this Mac, it flags a possible leftover session. A long runtime alone does not mean a session is stale.

- If you stopped mirroring in the original app, click **Check Again** (重新检测). PhoneMirror connects when the stream is free.
- If you no longer need the original session, choose **Release and Reconnect** (释放占用并重新连接) and confirm. This ends **all CoreDevice audio and video streams on that iPhone** and may interrupt other apps. A changed session requires fresh confirmation. Forced release is unavailable for unidentified sessions.
- When you close the window or quit, the helper tries to release its own streams. Disabling control alone keeps CoreDevice video running. If other clients are detected, PhoneMirror does not automatically stop all streams.

</details>

<details>
<summary><strong>Why is the device list empty, or why is a tool missing?</strong></summary>

- For view-only iPhone video over USB, choose **Direct iPhone Connection** (iPhone 直连…). Automatic discovery, screenshots, and logs require the corresponding `libimobiledevice` tools. Listing apps also requires `ideviceinstaller`.
- On Android, open **Connect Android** to check ADB and authorize debugging on the phone. The initial download needs internet access. A working local `adb` needs no additional download.
- Set executable paths manually under **Device Tools** (设备工具). AirPlay can use the macOS receiver. A separate receiver window requires UxPlay and GStreamer.

</details>

<details>
<summary><strong>Why are capture permissions required? What uses the network?</strong></summary>

- macOS treats USB iPhone video and audio as capture sources. It asks for camera access for video and microphone access for audio playback. Wireless iPhone mirroring, AirPlay, and wireless ADB may need local network access.
- Screenshots, recordings, logs, and OCR results are processed locally. For Android mirroring, audio playback, or querying launchable apps and encoders, PhoneMirror temporarily uploads scrcpy components to the phone. It removes them and the session's ADB forwards afterward.
- Device history stores identifiers, nicknames, last connection times, wireless addresses, and video settings in local preferences only. It does not store pairing codes.
- If you confirm **Repair HID Control** (修复免签控制), PhoneMirror downloads a pinned developer image from GitHub when needed, verifies it, and submits device personalization data to Apple for signing. When starting WDA automatically, Xcode may register the device and App ID.

</details>

<details>
<summary><strong>How do I import an IPA into LiveContainer?</strong></summary>

Install LiveContainer on the phone. Your Mac's `~/.zshrc` must define an `apps install` function that supports `--udid`. In **App Management** (应用管理), select **Import IPA to LC** (导入 IPA 到 LC…), then confirm the import or replacement on the phone.

</details>

## Build from source

On a **Mac**, install the full Xcode app, Swift 5.9 or later, and a toolchain that supports the Rust 2024 edition. Python 3 is used only to generate license notices during packaging. It is not required to run PhoneMirror.

```bash
git clone https://github.com/cxapython/PhoneMirror.git
cd PhoneMirror
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer  # Adjust for your installation
export CARGO_TARGET_DIR="$PWD/.build/coredevice"
cargo build --locked --manifest-path Helpers/PhoneHID/Cargo.toml
swift run PhoneMirror
```

### Tests and packaging

```bash
swift test
cargo test --locked --manifest-path Helpers/PhoneHID/Cargo.toml --target-dir .build/coredevice

# Run game input, movie audio, and iPhone HID tests
swift test --filter 'Game|MirrorMovieAudioTests|IOSAccessoryTests|IOSControlIntegrationTests'

# Test two-way text transfers with an isolated clipboard and simulated devices
swift test --filter Clipboard

# Build a universal DMG for Intel and Apple silicon
rustup target add aarch64-apple-darwin x86_64-apple-darwin
./scripts/package-dmg.sh
(cd dist && shasum -a 256 -c PhoneMirror-0.5.20-macos-universal.dmg.sha256)
```

The [key mapping tests](Tests/PhoneMirrorTests/GameKeyMappingTests.swift) simulate 19 keyboard and mouse inputs and check touch coordinates and release events in both landscape orientations. They capture HID packets on the Mac without a phone. See [landscape game mode](#landscape-game-mode) for physical device results. Integration tests that require a phone or developer image download are skipped by default.

<details>
<summary><strong>Project structure and third-party components</strong></summary>

| Directory | Contents |
| --- | --- |
| [Sources/PhoneMirror](Sources/PhoneMirror) | SwiftUI and AppKit windows, device management, and keymap editor |
| [Sources/MirrorCore](Sources/MirrorCore) | Device discovery, audio and video, control protocols, OCR, and recording |
| [Helpers/PhoneHID](Helpers/PhoneHID) | Rust helper for USB and Wi-Fi mirroring, HID input, file sharing, and developer images |
| [Tests](Tests) | Core modules, keyboard and mouse input, and optional physical device tests |
| [vendor](vendor) | Original files, checksums, and licenses for [scrcpy 5.1](vendor/scrcpy/README.md) (Apache-2.0) and [Appium WebDriverAgent 11.1.6](vendor/wda/README.md) (BSD) |

Rust dependencies are pinned in `Helpers/PhoneHID/Cargo.lock`. The packaged app includes license notices at `PhoneMirror.app/Contents/Resources/HID-NOTICES.txt`.

</details>
