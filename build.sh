#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/YuBox.app"
RESOURCES="$APP/Contents/Resources"
WORK="$ROOT/work"
ICONSET="$WORK/YuBox.iconset"
ARCH="${ARCH:-$(uname -m)}"

cleanup() {
  rm -rf "$WORK"
}
trap cleanup EXIT

rm -rf "$APP" "$WORK"
mkdir -p "$APP/Contents/MacOS" "$RESOURCES" "$ICONSET"

ICON_SOURCE="$ROOT/Assets/YuBox-AppIcon-1024.png"
if [ ! -f "$ICON_SOURCE" ]; then
  echo "未找到图标源文件: $ICON_SOURCE" >&2
  exit 1
fi
for points in 16 32 128 256 512; do
  pixels=$((points * 2))
  sips -z "$pixels" "$pixels" "$ICON_SOURCE" --out "$ICONSET/icon_${points}x${points}@2x.png" >/dev/null
  sips -z "$points" "$points" "$ICON_SOURCE" --out "$ICONSET/icon_${points}x${points}.png" >/dev/null
done
iconutil --convert icns "$ICONSET" --output "$RESOURCES/YuBox.icns"

UI_ASSETS="$ROOT/Assets/YuBoxUI"
if [ -d "$UI_ASSETS" ]; then
  cp "$UI_ASSETS"/*.png "$RESOURCES/"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
<key>CFBundleDisplayName</key><string>YuBox</string>
<key>CFBundleExecutable</key><string>YuBox</string>
<key>CFBundleIdentifier</key><string>com.yubox.menubar</string>
<key>CFBundleName</key><string>YuBox</string>
<key>CFBundleIconFile</key><string>YuBox.icns</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.2.0</string>
<key>CFBundleVersion</key><string>8</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppleEventsUsageDescription</key><string>YuBox 使用系统事件切换浅色和深色外观，并在需要时切换 Dock 自动隐藏。</string>
<key>NSAudioCaptureUsageDescription</key><string>YuBox 仅在调节单个应用音量时使用系统音频分流，不录制或上传任何音频内容。</string>
</dict></plist>
PLIST

SDK="$(xcrun --show-sdk-path --sdk macosx)"
compile_yubox() {
  swiftc -swift-version 5 -O -target "${1}-apple-macosx14.0" -sdk "$SDK" \
    "$ROOT"/Sources/QuickSwitch/*.swift \
    -framework SwiftUI -framework AppKit -framework ServiceManagement -framework IOKit \
    -framework CoreAudio -framework AudioToolbox -framework CoreServices \
    -o "$2"
}
if [ "$ARCH" = universal ]; then
  compile_yubox arm64 "$WORK/YuBox-arm64"
  compile_yubox x86_64 "$WORK/YuBox-x86_64"
  lipo -create "$WORK/YuBox-arm64" "$WORK/YuBox-x86_64" -output "$APP/Contents/MacOS/YuBox"
else
  compile_yubox "$ARCH" "$APP/Contents/MacOS/YuBox"
fi
codesign --force --deep --sign - "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP (${ARCH})"
