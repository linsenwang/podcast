#!/bin/sh
# 构建 iOS 原生 App，安装到已连接的 iPhone 并启动。
# 用法：./install.sh [设备 UDID]
# 不传 UDID 时取 Xcode 看到的第一个真机；Team ID 默认从 Apple Development 证书读取，
# 也可以用 DEVELOPMENT_TEAM 环境变量指定。
set -eu

cd "$(dirname "$0")"

PROJECT=ios/Podcast.xcodeproj
SCHEME=Podcast
BUILD_DIR=ios/build
BUNDLE=com.yangqian.podcast

if [ $# -ge 1 ]; then
    DEVICE=$1
else
    DEVICE=$(xcodebuild -project "$PROJECT" -scheme "$SCHEME" -showdestinations 2>/dev/null |
        sed -n 's/.*platform:iOS, arch:[^,]*, id:\([^,]*\), name:.*/\1/p' | head -n 1)
fi
if [ -z "${DEVICE:-}" ]; then
    echo "install.sh: 没有找到已连接的 iPhone；请解锁手机并在弹窗里点信任" >&2
    exit 1
fi

TEAM=${DEVELOPMENT_TEAM:-$(security find-certificate -c "Apple Development" -p |
    openssl x509 -noout -subject -nameopt sep_multiline |
    sed -n 's/^ *OU=//p' | head -n 1)}
if [ -z "$TEAM" ]; then
    echo "install.sh: 找不到 Apple Development 证书；请先在 Xcode 里登录 Apple ID" >&2
    exit 1
fi

echo "install.sh: 构建 ${SCHEME}（Team ${TEAM}，设备 ${DEVICE}）"
xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration Debug \
    -destination "id=$DEVICE" -derivedDataPath "$BUILD_DIR" \
    -allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM" build

APP=$BUILD_DIR/Build/Products/Debug-iphoneos/Podcast.app
echo "install.sh: 安装到 $DEVICE"
xcrun devicectl device install app --device "$DEVICE" "$APP"

echo "install.sh: 启动 $BUNDLE"
xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE"

echo "install.sh: 完成"
