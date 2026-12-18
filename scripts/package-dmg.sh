#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
if [[ $# != 0 ]]; then echo '用法：scripts/package-dmg.sh' >&2; exit 2; fi
version="0.5.20"
product="PhoneMirror"
bundle="com.cxapython.phonemirror"
network_usage="用于发现和连接已配对的 iPhone、检查本机 AirPlay 接收器，以及发现、配对和连接 Android 无线调试设备。"
out="$root/dist"
stage="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/phonemirror-dmg.XXXXXX")"
trap '/bin/rm -rf "$stage"' EXIT
app="$stage/$product.app"
main="$app/Contents/MacOS/$product"
helper="$app/Contents/Helpers/phone-hid"
/bin/mkdir -p "$out" "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources/ScrcpyNotices"

# Build isolated SwiftPM products so one architecture cannot overwrite the other.
inputs=()
for arch in arm64 x86_64; do
    args=(-c release --triple "$arch-apple-macosx13.0" --scratch-path ".build/$arch")
    swift build "${args[@]}"
    inputs+=("$(swift build "${args[@]}" --show-bin-path)/$product")
done
/usr/bin/lipo -create "${inputs[@]}" -output "$main"
/usr/bin/strip -S "$main"

# Prefer the rustup toolchain when a single-target Homebrew rustc is also installed.
(
    if command -v rustup >/dev/null && compiler="$(rustup which rustc)"; then
        export PATH="$(dirname "$compiler"):$PATH"
    fi
    export MACOSX_DEPLOYMENT_TARGET=13.0 CARGO_TARGET_DIR="$root/.build/coredevice"
    # Avoid embedding the build machine's home directory in Rust diagnostic strings.
    export RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }--remap-path-prefix=$HOME=~"
    manifest="$root/Helpers/PhoneHID/Cargo.toml"
    arm=aarch64-apple-darwin
    intel=x86_64-apple-darwin
    cargo build --release --locked --manifest-path "$manifest" --target "$arm" --target "$intel"
    /usr/bin/lipo -create "$CARGO_TARGET_DIR/$arm/release/phone-hid" \
        "$CARGO_TARGET_DIR/$intel/release/phone-hid" -output "$helper"
    cargo metadata --locked --format-version 1 --filter-platform "$arm" --filter-platform "$intel" --manifest-path "$manifest" |
        /usr/bin/python3 "$root/scripts/hid-notices.py" > "$app/Contents/Resources/HID-NOTICES.txt"
)
for executable in "$main" "$helper"; do
    /bin/chmod 755 "$executable"
    /usr/bin/lipo "$executable" -verify_arch arm64 x86_64
done
/usr/bin/codesign --force --sign - "$helper"

mirror="$root/vendor/scrcpy"
/usr/bin/install -m 644 "$root/Assets/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
/usr/bin/install -m 644 "$mirror/scrcpy-server-v5.1.jar" "$app/Contents/Resources/scrcpy-server-v5.1.jar"
/usr/bin/install -m 644 "$mirror/LICENSE" "$app/Contents/Resources/ScrcpyNotices/LICENSE"
/usr/bin/install -m 644 "$mirror/README.md" "$app/Contents/Resources/ScrcpyNotices/README.md"
wda="$root/vendor/wda"
/usr/bin/install -m 644 "$wda/appium-webdriveragent-11.1.6.tgz" "$app/Contents/Resources/"
/usr/bin/install -m 644 "$wda/LICENSE" "$app/Contents/Resources/WDA-LICENSE.txt"
/usr/bin/install -m 644 "$wda/README.md" "$app/Contents/Resources/WDA-README.md"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>PhoneMirror</string>
    <key>CFBundleIdentifier</key><string>$bundle</string>
    <key>CFBundleName</key><string>$product</string>
    <key>CFBundleIconFile</key><string>AppIcon.icns</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>53</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSCameraUsageDescription</key><string>macOS 通过视频采集权限读取你选择的 USB iPhone 屏幕，不使用 Mac 摄像头。</string>
    <key>NSMicrophoneUsageDescription</key><string>USB 投屏默认在 Mac 播放所选 iPhone 的声音。macOS 需要音频采集权限，不使用 Mac 麦克风。</string>
    <key>NSLocalNetworkUsageDescription</key><string>$network_usage</string>
    <key>NSBonjourServices</key><array><string>_airplay._tcp</string><string>_remotepairing._tcp</string><string>_adb-tls-pairing._tcp</string><string>_adb-tls-connect._tcp</string></array>
    <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
if [[ -n "${PHONEMIRROR_BUNDLE_ADB:-}" ]]; then
    [[ -x "$PHONEMIRROR_BUNDLE_ADB" && -r "${PHONEMIRROR_ADB_NOTICE:-}" ]] || { echo '请同时提供可执行 ADB 与 NOTICE。' >&2; exit 1; }
    /usr/bin/lipo "$PHONEMIRROR_BUNDLE_ADB" -verify_arch arm64 x86_64
    /usr/bin/install -m 755 "$PHONEMIRROR_BUNDLE_ADB" "$app/Contents/Resources/adb"
    /usr/bin/install -m 644 "$PHONEMIRROR_ADB_NOTICE" "$app/Contents/Resources/adb-NOTICE.txt"
    /usr/bin/codesign --force --sign - "$app/Contents/Resources/adb"
    "$app/Contents/Resources/adb" version >/dev/null
fi
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --deep --strict --all-architectures "$app"
/bin/ln -s /Applications "$stage/Applications"
# Omit the repository language switch and the disk image's own checksum.
/usr/bin/sed -e '/href="README\.md"/d' -e '/SHA-256：<code>/d' "$root/README.zh-CN.md" > "$stage/使用说明.md"

name="$product-$version-macos-universal.dmg"
/usr/bin/hdiutil create -quiet -fs HFS+ -volname "$product" -srcfolder "$stage" -format UDZO "$out/$name" -ov
/usr/bin/hdiutil verify -quiet "$out/$name"
(cd "$out" && /usr/bin/shasum -a 256 "$name" > "$name.sha256")
/usr/bin/du -h "$out/$name"
