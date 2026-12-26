#!/bin/sh
# CamView YOLO 一键安装脚本（在越狱设备上以 root 运行）
# 用法: sh install.sh
set -e

DIR=$(cd "$(dirname "$0")" && pwd)
APP=/Applications/CamView.app
DEB="$DIR/packages/com.research.camview_1.0_iphoneos-arm.deb"
IPA="$DIR/packages/CamView-YOLO-1.0.ipa"

if [ "$(id -u)" != "0" ]; then
    echo "请以 root 运行（SSH 登录 root 后执行）"
    exit 1
fi

echo "==> 1/3 安装 App 到 $APP"
if [ -f "$DEB" ] && command -v dpkg >/dev/null 2>&1; then
    dpkg -i "$DEB"
elif [ -f "$IPA" ] && command -v unzip >/dev/null 2>&1; then
    TMP=$(mktemp -d /tmp/camview_install.XXXXXX)
    unzip -q -o "$IPA" -d "$TMP"
    rm -rf "$APP"
    mkdir -p "$APP"
    cp -a "$TMP/Payload/CamView.app/." "$APP/"
    rm -rf "$TMP"
    chown -R mobile:admin "$APP"
    chmod 755 "$APP/CamView"
    command -v uicache >/dev/null 2>&1 && uicache -p "$APP" >/dev/null 2>&1 || true
else
    echo "未找到可用安装包（deb/ipa）或 dpkg/unzip 不可用" >&2
    exit 1
fi

echo "==> 2/3 查找 CamView 数据容器"
CONTAINER=""
if [ -L /var/mobile/CamViewModels ]; then
    LNK=$(readlink /var/mobile/CamViewModels 2>/dev/null || true)
    if [ -n "$LNK" ] && [ -d "$LNK" ]; then
        CONTAINER=$(dirname "$(dirname "$LNK")")
    fi
fi

if [ -z "$CONTAINER" ] || [ ! -d "$CONTAINER" ]; then
    FALLBACK=""
    for m in /var/mobile/Containers/Data/Application/*/.com.apple.mobile_container_manager.metadata.plist; do
        [ -f "$m" ] || continue
        if tr -cd '\40-\176' < "$m" 2>/dev/null | grep -qE 'com\.research\.camview|CamView'; then
            d=$(dirname "$m")
            if [ -f "$d/Documents/camview.log" ]; then
                CONTAINER="$d"
                break
            fi
            [ -z "$FALLBACK" ] && FALLBACK="$d"
        fi
    done
    if [ -z "$CONTAINER" ] && [ -n "$FALLBACK" ]; then
        CONTAINER="$FALLBACK"
    fi
fi

if [ -z "$CONTAINER" ] || [ ! -d "$CONTAINER" ]; then
    echo "未找到 CamView 数据容器（App 可能尚未启动过）。"
    echo "App 本体已安装完成；请先启动一次 App："
    echo "  uiopen com.research.camview"
    echo "然后重新运行: sh \"$DIR/install.sh\""
    exit 0
fi

echo "==> 3/3 复制模型到 $CONTAINER/Documents/models"
MODELS="$CONTAINER/Documents/models"
mkdir -p "$MODELS"
cp -f "$DIR/models/"*.onnx "$MODELS/" 2>/dev/null || true
chown -R mobile:mobile "$MODELS"
ln -sfn "$MODELS" /var/mobile/CamViewModels
chown -h mobile:mobile /var/mobile/CamViewModels 2>/dev/null || true

echo "模型已安装:"
ls -la "$MODELS"
echo "软链: /var/mobile/CamViewModels -> $MODELS"
echo "完成。启动/重启 App: killall CamView 2>/dev/null; uiopen com.research.camview"
