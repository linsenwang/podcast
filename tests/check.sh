#!/bin/bash
# 在仓库的任意目录运行。iOS 测试只用本脚本新建的临时模拟器。
set -euo pipefail
cd "$(dirname "$0")/.."

mode=${1:-quick}
case "$mode" in
    quick)
        node --check www/app.js
        node --input-type=module --check < www/manage.js
        node --check www/sw.js
        node --test tests/web/*.test.js
        python3 -B -W error -m unittest feeds.test_app thumbs.test_thumbs
        (cd ios/signing && python3 -B -W error -m unittest test_renew)
        exit 0
        ;;
    browser)
        node --test tests/web/chrome.js
        exit 0
        ;;
    ios|ios-unit|release) ;;
    *) echo '用法 tests/check.sh [quick|browser|ios-unit|ios|release]' >&2; exit 2 ;;
esac

build=(xcodebuild -project ios/Podcast.xcodeproj -scheme Podcast -disableAutomaticPackageResolution
       -derivedDataPath "${PODCAST_DERIVED_DATA:-$PWD/ios/build/checks}")
if [[ "$mode" == release ]]; then
    "${build[@]}" -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
    exit 0
fi

if [[ "$mode" == ios && ! -e ios/build/reader-bg-video.mp4 ]]; then
    if command -v ffmpeg >/dev/null 2>&1; then
        mkdir -p ios/build
        # 短视频只用于播放、切后台和恢复检查，没有外部素材或声音。
        ffmpeg -n -loglevel error -f lavfi -i 'color=c=0x256680:s=640x360:r=24' \
            -f lavfi -i 'anullsrc=r=44100:cl=stereo' -t 24 -c:v libx264 -pix_fmt yuv420p \
            -c:a aac -movflags +faststart ios/build/reader-bg-video.mp4
    else
        echo '未安装 ffmpeg 且未提供 reader-bg-video.mp4，缺少视频时将跳过两项视频测试。' >&2
    fi
fi

type=${PODCAST_SIMULATOR_TYPE:-iPhone-17-Pro}
simulator=$(xcrun simctl create "Podcast-Check-$$" "com.apple.CoreSimulator.SimDeviceType.$type")
cleanup_test_simulator() {
    xcrun simctl shutdown "$simulator" >/dev/null 2>&1 || true
    xcrun simctl delete "$simulator"
}
trap cleanup_test_simulator EXIT

if [[ "$mode" == ios-unit ]]; then
    build+=(-only-testing:PodcastTests)
fi
# 测试所需的 HTTP 端点由各用例绑定在回环地址，未注入服务时不连接真实后端。
"${build[@]}" -destination "platform=iOS Simulator,id=$simulator" \
    -parallel-testing-enabled NO PODCAST_SERVER_URL=http://127.0.0.1:1/ \
    SMB_HOST= SMB_PREVIOUS_HOST= SMB_USERNAME= SMB_SHARES= test
