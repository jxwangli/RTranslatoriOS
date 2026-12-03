#!/usr/bin/env bash
# 下载 opus-mt (Marian) 的 ONNX 模型到内置资源目录，构建时会整体拷进 .app。
#
# 用法:
#   Scripts/fetch-models.sh                  # 默认 en-zh zh-en，int8 量化
#   Scripts/fetch-models.sh en-zh            # 只下中英
#   MODEL_QUANT=fp32 Scripts/fetch-models.sh # 用 fp32（更大更准）
#   HF_ENDPOINT=https://hf-mirror.com Scripts/fetch-models.sh   # 国内镜像
set -euo pipefail

ENDPOINT="${HF_ENDPOINT:-https://huggingface.co}"
QUANT="${MODEL_QUANT:-int8}"
DEST="${MODEL_DEST:-RTranslatoriOS/Resources/Models/Marian}"

PAIRS=("$@")
if [ ${#PAIRS[@]} -eq 0 ]; then
  PAIRS=(en-zh zh-en)
fi

SUFFIX=""
if [ "$QUANT" != "fp32" ]; then
  SUFFIX="_${QUANT}"
fi

mkdir -p "$DEST"
total=0

for pair in "${PAIRS[@]}"; do
  repo="Xenova/opus-mt-${pair}"
  out="${DEST}/${pair}"
  mkdir -p "$out"

  echo "==> ${pair} (${QUANT})"

  for name in encoder_model decoder_model decoder_with_past_model; do
    target="${out}/${name}.onnx"
    if [ -s "$target" ]; then
      echo "    skip ${name}.onnx（已存在）"
    else
      curl -L --fail --retry 3 --retry-delay 2 --max-time 1800 \
        -o "$target" \
        "${ENDPOINT}/${repo}/resolve/main/onnx/${name}${SUFFIX}.onnx"
    fi
  done

  # vocab.json 是模型真正的 id 空间（两端合并的联合词表），
  # 少了它 spm 的 id 会被当成另一套词表，整句都会翻错。
  for name in config.json generation_config.json source.spm target.spm vocab.json; do
    target="${out}/${name}"
    if [ -s "$target" ]; then
      echo "    skip ${name}（已存在）"
    else
      curl -L --fail --retry 3 --retry-delay 2 --max-time 300 \
        -o "$target" "${ENDPOINT}/${repo}/resolve/main/${name}"
    fi
  done

  size=$(du -sm "$out" | cut -f1)
  echo "    ${pair}: ${size} MB"
  total=$((total + size))
done

# 去掉占位文件，避免被当成资源
find "$DEST" -name ".gitkeep" -delete 2>/dev/null || true

echo "==> 模型总计 ${total} MB"
