#!/bin/bash
# 编旧系统检查要用的 iOS 包：新版 App 加界面测试，还有 App Store 现在的版本（升级用）。
# 用法：old-systems-build-ios.sh <新版源码> <旧版源码> <输出目录>
# 产物：<输出目录>/ios-products.tar.gz，解开是 Products/，里面有 .xctestrun、新版的包、old/Copymunk.app
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NEW=$(cd "$1" && pwd); OLD=$(cd "$2" && pwd)
mkdir -p "$3/logs"; OUT=$(cd "$3" && pwd)
WORK=$(mktemp -d "${RUNNER_TEMP:-/tmp}/old-systems.XXXXXX")

# 要 ad-hoc 签名，不能像 ci.yml 那样整个不签：不签就没有 App Group，历史库打不开，
# 看到的只会是「打不开历史」那一页
SETTINGS=(ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual
          DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER=)

xcodebuild -version | tee "$OUT/logs/xcode.txt"

build_new() {
  xcodebuild build-for-testing -project "$NEW/Copyo.xcodeproj" -scheme CopyoIOSUITests \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$WORK/new" "${SETTINGS[@]}" >"$1" 2>&1
}
errors() { grep -E '(error|fatal error):' "$1" | sort -u | head -30 || true; }

# 检查用的流程不放进工程：放进去的话，查别的提交时就没有它了。这里临时拷进测试目录再编
FLOWS="$NEW/CopyoIOSUITests/OldSystemChecks.swift"
[ ! -e "$FLOWS" ] || { echo "$FLOWS 已经有了，不覆盖"; exit 1; }
trap 'rm -f "$FLOWS"' EXIT
cp "$HERE/OldSystemChecks.swift" "$FLOWS"
echo "==> 编新版和界面测试"
if ! build_new "$OUT/logs/new.log"; then
  errors "$OUT/logs/new.log"
  echo "::warning::带上 OldSystemChecks.swift 编不过，去掉它再编一次，先保住截图和已有的测试"
  rm "$FLOWS"
  build_new "$OUT/logs/new-without-flows.log" || { errors "$OUT/logs/new-without-flows.log"; exit 1; }
fi

echo "==> 编旧版"
xcodebuild build -project "$OLD/Copyo.xcodeproj" -scheme 'Copyo iOS' -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$WORK/old" "${SETTINGS[@]}" \
  >"$OUT/logs/old.log" 2>&1 || { errors "$OUT/logs/old.log"; exit 1; }

P="$WORK/new/Build/Products"
test -d "$P/Debug-iphonesimulator/Copymunk.app"
ls "$P"/*.xctestrun
mkdir -p "$P/old"
cp -R "$WORK/old/Build/Products/Debug-iphonesimulator/Copymunk.app" "$P/old/Copymunk.app"
# upload-artifact 会丢掉可执行位，先打成一个 tar
tar -czf "$OUT/ios-products.tar.gz" -C "$WORK/new/Build" Products
ls -lh "$OUT/ios-products.tar.gz"
