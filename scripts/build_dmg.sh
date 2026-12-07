#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="HaloConvert"
APP_VERSION="${APP_VERSION:-1.0.1}"
ARCH_LABEL="${ARCH_LABEL:-$(uname -m)}"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
DMG_NAME="${APP_NAME}-${APP_VERSION}-macOS-${ARCH_LABEL}.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"

EXISTING_VER=""
if [[ -f "$APP_BUNDLE/Contents/Info.plist" ]]; then
  EXISTING_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || true)"
fi

if [[ ! -d "$APP_BUNDLE" || "$EXISTING_VER" != "$APP_VERSION" ]]; then
  echo "==> 自动构建 $APP_NAME v$APP_VERSION ..."
  APP_VERSION="$APP_VERSION" "$ROOT_DIR/scripts/build_app.sh"
fi

STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/HaloConvertDMG.XXXXXX")"
cleanup() {
  rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

echo "==> 准备 DMG 安装镜像内容..."
ditto "$APP_BUNDLE" "$STAGING_DIR/$APP_NAME.app"
ln -s /Applications "$STAGING_DIR/Applications"

rm -f "$DMG_PATH"
echo "==> 正在封装压缩 DMG 镜像：$DMG_PATH"
DMG_OK=0
for attempt in 1 2 3; do
  if hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$STAGING_DIR" \
    -ov \
    -format UDZO \
    "$DMG_PATH"; then
    DMG_OK=1
    break
  fi
  echo "    ⚠️ hdiutil 第 ${attempt} 次封装遇 Spotlight 占用（资源忙），2 秒后重试..."
  rm -f "$DMG_PATH"
  sleep 2
done
if [[ "$DMG_OK" -ne 1 ]]; then
  echo "错误：hdiutil 连续 3 次封装 DMG 失败" >&2
  exit 1
fi

echo "==> 生成 SHA-256 校验文件（相对文件名，支持终端用户直接 shasum -a 256 -c）..."
(cd "$DIST_DIR" && shasum -a 256 "$DMG_NAME") > "${DMG_PATH}.sha256"

echo "==> DMG 打包完成！"
echo "镜像路径：$DMG_PATH"
echo "大小：$(du -sh "$DMG_PATH" | awk '{print $1}')"
cat "${DMG_PATH}.sha256"
