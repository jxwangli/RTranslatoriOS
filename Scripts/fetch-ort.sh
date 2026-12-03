#!/usr/bin/env bash
# 下载 ONNX Runtime iOS xcframework，并按目标平台把静态库与头文件放到
# ThirdParty/onnxruntime/（工程里写死的 LIBRARY_SEARCH_PATHS）。
#
# 用法: Scripts/fetch-ort.sh device|simulator
set -euo pipefail

PLATFORM="${1:-device}"
VERSION="1.20.1"
DEST="ThirdParty/onnxruntime"
ZIP_URL="https://github.com/DeNA/onnxruntime-builder/releases/download/${VERSION}/onnxruntime-ios-xcframework-minimal-${VERSION}.zip"

rm -rf "$DEST"
mkdir -p "$DEST"

echo "==> downloading $ZIP_URL"
curl -L --retry 3 --retry-delay 2 -o /tmp/ort-ios.zip "$ZIP_URL"
rm -rf /tmp/ort-ios && mkdir -p /tmp/ort-ios
unzip -q /tmp/ort-ios.zip -d /tmp/ort-ios

XCFW=$(find /tmp/ort-ios -maxdepth 5 -type d -name "onnxruntime.xcframework" | head -1)
if [ -z "$XCFW" ]; then
  echo "ERROR: onnxruntime.xcframework not found"; find /tmp/ort-ios -maxdepth 5 -type d | head -40; exit 1
fi
echo "==> xcframework: $XCFW"
ls -1 "$XCFW"

if [ "$PLATFORM" = "simulator" ]; then
  SLICE=$(find "$XCFW" -maxdepth 1 -type d -name "*simulator*" | head -1)
else
  # 真机 slice：ios-arm64（排除带 simulator 字样的目录）
  SLICE=$(find "$XCFW" -maxdepth 1 -type d -name "ios-arm64" | head -1)
  if [ -z "$SLICE" ]; then
    SLICE=$(find "$XCFW" -maxdepth 1 -type d -name "*arm64*" ! -name "*simulator*" | head -1)
  fi
fi
if [ -z "$SLICE" ]; then
  echo "ERROR: no slice for platform=$PLATFORM"; ls -1 "$XCFW"; exit 1
fi
echo "==> slice: $SLICE"

FW=$(find "$SLICE" -maxdepth 3 -type d -name "onnxruntime.framework" | head -1)
if [ -n "$FW" ]; then
  cp "$FW/onnxruntime" "$DEST/libonnxruntime.a"
  if [ -d "$FW/Headers" ]; then cp -R "$FW/Headers/." "$DEST/"; fi
else
  LIB=$(find "$SLICE" -name "libonnxruntime.a" -type f | head -1)
  if [ -z "$LIB" ]; then
    echo "ERROR: static library not found in $SLICE"; find "$SLICE" -maxdepth 3 | head -30; exit 1
  fi
  cp "$LIB" "$DEST/libonnxruntime.a"
fi

# 头文件兜底：任意 slice 下的 Headers 都可以
if ! ls "$DEST"/onnxruntime_c_api.h >/dev/null 2>&1; then
  HDR=$(find "$XCFW" -type d -name Headers | head -1)
  if [ -n "$HDR" ]; then cp -R "$HDR/." "$DEST/"; fi
fi

echo "==> result"
ls -la "$DEST"
file "$DEST/libonnxruntime.a" || true
lipo -info "$DEST/libonnxruntime.a" || true
