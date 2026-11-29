#!/bin/bash
# 本地打包：Release 构建 → ad-hoc 签名 → 压成可以给更新器吃的 zip。
#
#   ./Scripts/package.sh            # 版本取 project.pbxproj 里的 MARKETING_VERSION
#   ./Scripts/package.sh 1.2.0      # 临时指定版本号（只影响产物名，不改工程）
#
# 产物：build/SwiftAI.zip（app 在 zip 根目录，更新器解压后直接找 SwiftAI.app）
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
BUILD="$ROOT/build"
VERSION="${1:-$(grep -m1 'MARKETING_VERSION' SwiftAI.xcodeproj/project.pbxproj | sed 's/.*= \(.*\);/\1/' | tr -d ' ')}"

rm -rf "$BUILD"
mkdir -p "$BUILD"

echo "==> 构建 Release $VERSION"
xcodebuild -project SwiftAI.xcodeproj -scheme SwiftAI -configuration Release \
  -derivedDataPath "$BUILD/dd" \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=YES \
  build | tail -5

APP="$BUILD/dd/Build/Products/Release/SwiftAI.app"
[ -d "$APP" ] || { echo "找不到 $APP"; exit 1; }

echo "==> ad-hoc 签名"
codesign --force --deep --sign - "$APP"

echo "==> 打包"
ditto -c -k --keepParent "$APP" "$BUILD/SwiftAI.app.zip"
# 更新器期望 zip 根目录里直接是 SwiftAI.app
mv "$BUILD/SwiftAI.app.zip" "$BUILD/SwiftAI-$VERSION.zip"
mkdir -p "$BUILD/flat" && ditto -x -k "$BUILD/SwiftAI-$VERSION.zip" "$BUILD/flat"
(cd "$BUILD/flat" && zip -qry "../SwiftAI.zip" .)

# 顺手做一个 dmg：手动安装用（拖进 /Applications），更新器仍然用 zip。
echo "==> 制作 dmg"
hdiutil create -volname "SwiftAI" -srcfolder "$APP" -ov -format UDZO "$BUILD/SwiftAI.dmg" >/dev/null
shasum -a 256 "$BUILD/SwiftAI.dmg" > "$BUILD/SwiftAI.dmg.sha256"

echo "==> 完成"
ls -la "$BUILD/SwiftAI.zip" "$BUILD/SwiftAI.dmg"
shasum -a 256 "$BUILD/SwiftAI.zip" | awk '{print "zip sha256:", $1}'
