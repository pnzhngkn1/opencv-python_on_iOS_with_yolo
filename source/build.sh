#!/bin/sh
# 在越狱设备上重新编译 CamView 二进制并 ldid 签名
# 用法: sh build.sh [输出路径]
set -e

ROOT=$(cd "$(dirname "$0")" && pwd)
SDK="${SDK:-/opt/theos/sdks/iPhoneOS12.4.sdk}"
PY_PREFIX="${PY_PREFIX:-/usr/local/python3}"
OUT="${1:-$ROOT/CamView}"

if [ ! -d "$SDK" ]; then
    echo "找不到 iOS SDK: $SDK（可用环境变量 SDK=... 指定）" >&2
    exit 1
fi
if [ ! -f "$PY_PREFIX/lib/libpython3.15.a" ]; then
    echo "找不到 libpython3.15.a: $PY_PREFIX/lib（可用环境变量 PY_PREFIX=... 指定）" >&2
    exit 1
fi

clang -target arm64-apple-ios12.5 -isysroot "$SDK" -fobjc-arc -O2 \
    -I"$PY_PREFIX/include/python3.15" \
    -Wl,-force_load,"$PY_PREFIX/lib/libpython3.15.a" -Wl,-export_dynamic \
    -framework UIKit -framework Foundation -framework AVFoundation -framework CoreMedia \
    -framework CoreGraphics -framework CoreVideo -framework QuartzCore -framework CoreFoundation \
    -ldl /usr/lib/libintl.9.dylib \
    -o "$OUT" "$ROOT/main.m"

ldid -S"$ROOT/entitlements.plist" "$OUT"
echo "已生成并签名: $OUT"
