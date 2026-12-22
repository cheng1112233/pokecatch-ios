#!/usr/bin/env bash
# 在 Mac 上生成「未签名 IPA」，供爱思助手 / Sideloadly / AltStore / 轻松签 等自签工具使用。
#
# 用法：
#   1. 打开「终端」，cd 到本工程根目录（本脚本的上一级）
#   2. 执行：bash scripts/build-unsigned-ipa.sh
#   3. 完成后得到：PokeCatch-unsigned.ipa
#
# 需要：macOS + Xcode（只需安装，不需要登录 Apple ID、不需要开发者账号）

set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> 开始编译（Release / iphoneos / 不签名）…"
xcodebuild \
  -project PokeCatch.xcodeproj \
  -scheme PokeCatch \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" \
  build

APP_PATH="build/Build/Products/Release-iphoneos/PokeCatch.app"
if [ ! -d "$APP_PATH" ]; then
  echo "!! 找不到构建产物：$APP_PATH" >&2
  exit 1
fi

echo "==> 打包 IPA…"
rm -rf Payload PokeCatch-unsigned.ipa
mkdir -p Payload
cp -R "$APP_PATH" Payload/
chmod +x "Payload/PokeCatch.app/PokeCatch"
zip -r -q PokeCatch-unsigned.ipa Payload

echo "==> 完成：$(pwd)/PokeCatch-unsigned.ipa"
echo "    用自签工具导入这个 IPA，用你自己的 Apple ID 签名安装即可。"