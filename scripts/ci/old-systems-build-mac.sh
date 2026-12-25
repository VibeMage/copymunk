#!/bin/bash
# 编旧系统检查要用的 Mac 包：新版、v1.3.1（升级用），还有发按键、读界面用的小工具。
# 用法：old-systems-build-mac.sh <新版源码> <旧版源码> <日志目录>
# 产物在当前目录的 build-mac/ 下。签名设置照 ci.yml：整个不签，只有链接器自己加的 ad-hoc 签名
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p build-mac "$3/logs"; LOGS=$(cd "$3/logs" && pwd)
xcodebuild -version | tee "$LOGS/xcode.txt"

build() {   # build <源码> <名字>
  echo "==> 编 $2"
  xcodebuild build -project "$1/Copyo.xcodeproj" -scheme Copyo -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "build-mac/dd-$2" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    "CODE_SIGN_IDENTITY[sdk=macosx*]=" CODE_SIGN_ENTITLEMENTS="" DEVELOPMENT_TEAM="" \
    PROVISIONING_PROFILE_SPECIFIER="" >"$LOGS/build-$2.log" 2>&1 \
    || { grep -E '(error|fatal error):' "$LOGS/build-$2.log" | sort -u | head -30; exit 1; }
  mkdir -p "build-mac/$2"
  rm -rf "build-mac/$2/Copymunk.app"   # 已经有的话，cp -R 会拷进它里面去，用到的还是旧包
  cp -R "build-mac/dd-$2/Build/Products/Debug/Copymunk.app" "build-mac/$2/Copymunk.app"
}
build "$1" new
build "$2" old
xcrun swiftc -O "$HERE/mactool.swift" -o build-mac/mactool
