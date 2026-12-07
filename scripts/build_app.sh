#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="HaloConvert"
APP_VERSION="${APP_VERSION:-1.0.1}"
BUILD_NUMBER="${BUILD_NUMBER:-2}"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
BUILD_MOD_DIR="$ROOT_DIR/.build/native-modules"
ICON_PATH="$ROOT_DIR/Resources/AppIcon.icns"

cd "$ROOT_DIR"

ensure_app_icon() {
  if [[ ! -f "$ICON_PATH" || "$ROOT_DIR/scripts/generate_icon.swift" -nt "$ICON_PATH" ]]; then
    echo "    • 生成 macOS 原生应用图标 AppIcon.icns..."
    mkdir -p "$BUILD_MOD_DIR"
    local ICON_TOOL="$BUILD_MOD_DIR/generate_icon_tool"
    swiftc -O "$ROOT_DIR/scripts/generate_icon.swift" -framework CoreGraphics -framework ImageIO -o "$ICON_TOOL"
    "$ICON_TOOL" "$ICON_PATH"
  fi
}

build_with_swiftc() {
  echo "==> [1/4] 检测到纯 Command Line Tools 环境，使用 swiftc 按模块独立编译..."
  rm -rf "$BUILD_MOD_DIR"
  mkdir -p "$BUILD_MOD_DIR"

  local SDK
  SDK="$(xcrun --sdk macosx --show-sdk-path)"
  local TARGET_TRIPLE
  TARGET_TRIPLE="$(uname -m)-apple-macosx11.0"
  local COMMON_FLAGS=(-O -sdk "$SDK" -target "$TARGET_TRIPLE" -I "$BUILD_MOD_DIR")

  echo "    • 编译模块 HaloCore..."
  swiftc "${COMMON_FLAGS[@]}" -whole-module-optimization -parse-as-library -emit-module -emit-module-path "$BUILD_MOD_DIR/HaloCore.swiftmodule" \
    -module-name HaloCore -c Sources/HaloCore/*.swift -o "$BUILD_MOD_DIR/HaloCore.o"

  echo "    • 编译模块 HaloConverters..."
  swiftc "${COMMON_FLAGS[@]}" -whole-module-optimization -parse-as-library -emit-module -emit-module-path "$BUILD_MOD_DIR/HaloConverters.swiftmodule" \
    -module-name HaloConverters -c \
    Sources/HaloConverters/DefaultConverterRegistry.swift \
    Sources/HaloConverters/Image/*.swift \
    Sources/HaloConverters/PDF/*.swift \
    Sources/HaloConverters/Document/*.swift \
    Sources/HaloConverters/Media/*.swift \
    Sources/HaloConverters/Utility/*.swift \
    -o "$BUILD_MOD_DIR/HaloConverters.o"

  echo "    • 编译模块 HaloEventMonitor..."
  swiftc "${COMMON_FLAGS[@]}" -whole-module-optimization -parse-as-library -emit-module -emit-module-path "$BUILD_MOD_DIR/HaloEventMonitor.swiftmodule" \
    -module-name HaloEventMonitor -c Sources/HaloEventMonitor/*.swift \
    -o "$BUILD_MOD_DIR/HaloEventMonitor.o"

  echo "    • 编译模块 HaloRadialUI..."
  swiftc "${COMMON_FLAGS[@]}" -whole-module-optimization -parse-as-library -emit-module -emit-module-path "$BUILD_MOD_DIR/HaloRadialUI.swiftmodule" \
    -module-name HaloRadialUI -c Sources/HaloRadialUI/*.swift \
    -o "$BUILD_MOD_DIR/HaloRadialUI.o"

  echo "    • 编译并链接主程序 HaloConvertApp..."
  swiftc "${COMMON_FLAGS[@]}" -module-name HaloConvertApp \
    Sources/HaloConvertApp/*.swift \
    "$BUILD_MOD_DIR/HaloCore.o" \
    "$BUILD_MOD_DIR/HaloConverters.o" \
    "$BUILD_MOD_DIR/HaloEventMonitor.o" \
    "$BUILD_MOD_DIR/HaloRadialUI.o" \
    -framework AppKit -framework SwiftUI -framework PDFKit -framework Quartz -framework Vision \
    -framework AVFoundation -framework CoreText -framework ImageIO -framework CoreGraphics \
    -framework CoreImage -framework ApplicationServices -framework UniformTypeIdentifiers -framework CryptoKit \
    -o "$BUILD_MOD_DIR/$APP_NAME"

  BIN_PATH="$BUILD_MOD_DIR/$APP_NAME"
}

if [[ "${UNIVERSAL_BUILD:-0}" == "1" ]]; then
  echo "==> [1/4] 正在通过 SwiftPM 构建 Universal (arm64 + x86_64) Release 二进制..."
  swift build -c release --arch arm64 --arch x86_64
  BIN_PATH="$ROOT_DIR/.build/apple/Products/Release/$APP_NAME"
elif xcrun --sdk macosx --find xctest >/dev/null 2>&1; then
  echo "==> [1/4] 正在通过 SwiftPM Release 编译 $APP_NAME ..."
  swift build -c release
  BIN_PATH="$ROOT_DIR/.build/release/$APP_NAME"
else
  build_with_swiftc
fi

if [[ ! -f "$BIN_PATH" ]]; then
  echo "错误：未找到编译产物 $BIN_PATH"
  exit 1
fi

ensure_app_icon

echo "==> [2/4] 正在组装标准 macOS App Bundle：$APP_BUNDLE"
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

if [[ -f "$ICON_PATH" ]]; then
  cp "$ICON_PATH" "$RESOURCES_DIR/AppIcon.icns"
fi

for lproj in "$ROOT_DIR"/Resources/*.lproj; do
  if [[ -d "$lproj" ]]; then
    cp -R "$lproj" "$RESOURCES_DIR/"
  fi
done

cat > "$CONTENTS_DIR/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>HaloConvert</string>
    <key>CFBundleDisplayName</key>
    <string>HaloConvert</string>
    <key>CFBundleIdentifier</key>
    <string>com.haloconvert.macos</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleExecutable</key>
    <string>HaloConvert</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
    </array>
    <key>LSMinimumSystemVersion</key>
    <string>11.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>HaloConvert communicates with Finder and installed Office apps to read multi-selected files and perform high-fidelity Word/PDF conversions when enabled.</string>
    <key>NSDesktopFolderUsageDescription</key>
    <string>HaloConvert reads selected files on your Desktop and saves converted outputs next to the originals.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>HaloConvert reads selected files in your Documents folder and saves converted outputs next to the originals.</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>HaloConvert reads selected files in your Downloads folder and saves converted outputs next to the originals.</string>
    <key>NSRemovableVolumesUsageDescription</key>
    <string>HaloConvert reads selected files on external drives and saves converted outputs next to the originals.</string>
</dict>
</plist>
EOF

plutil -lint "$CONTENTS_DIR/Info.plist" >/dev/null
for strings_file in "$RESOURCES_DIR"/*.lproj/*.strings; do
  if [[ -f "$strings_file" ]]; then
    plutil -lint "$strings_file" >/dev/null
  fi
done

echo "==> [3/4] 正在对应用进行签名..."
if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
  echo "    • 使用外部指定证书签名：${CODESIGN_IDENTITY}"
  codesign --force --sign "${CODESIGN_IDENTITY}" "$APP_BUNDLE"
else
  DEV_CERT_HASH="$(security find-identity -v -p codesigning 2>/dev/null | awk '/"HaloConvert Dev"/ { print $2; exit }')"
  if [[ -n "$DEV_CERT_HASH" ]]; then
    echo "    • 使用本地固定证书「HaloConvert Dev」（SHA-1: ${DEV_CERT_HASH}）签名（重编不丢辅助功能权限）"
    codesign --force --sign "$DEV_CERT_HASH" "$APP_BUNDLE"
  else
    echo "    • 使用 Ad-hoc 本地签名（提示：在钥匙串创建名为 HaloConvert Dev 的代码签名证书可避免重编后重新勾选辅助功能）"
    codesign --force --sign - "$APP_BUNDLE"
  fi
fi

echo "==> [4/4] 打包完成！"
echo "应用路径：$APP_BUNDLE"
echo "大小：$(du -sh "$APP_BUNDLE" | awk '{print $1}')"
