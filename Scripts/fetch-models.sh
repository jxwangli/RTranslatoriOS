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
# 执行 .ort 转换的解释器（CI 里用 setup-python 提供的 python）
PY="${PY:-python3}"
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

  # ---- 转成 ORT 格式 ----
  # iOS 上用的 onnxruntime 是 minimal 构建，编译期就把 ONNX protobuf 解析器
  # 去掉了，只能加载预转换的 .ort。转换成功后删掉 .onnx 以控制包体积。
  if "$PY" -c "import onnxruntime, onnx" >/dev/null 2>&1; then
    converted=1
    for name in encoder_model decoder_model decoder_with_past_model; do
      if [ -f "${out}/${name}.onnx" ]; then
        echo "    .ort <- ${name}.onnx"
        # 注意参数顺序：--optimization_style 是 nargs='+'，写在后面会把
        # 模型路径一起当成取值（"invalid choice: '...onnx'"），所以位置参数
        # 必须放前面。
        "$PY" -m onnxruntime.tools.convert_onnx_models_to_ort \
          "${out}/${name}.onnx" --optimization_style Fixed || converted=0
      fi
    done
    if [ "$converted" = "1" ] && ls "${out}"/*.ort >/dev/null 2>&1; then
      rm -f "${out}"/*.onnx
      echo "    .ort ok（已删除 .onnx）"
    else
      echo "    !!! .ort 转换失败，保留 .onnx —— iOS minimal runtime 将无法加载"
    fi
  else
    echo "    !!! 缺少 onnxruntime/onnx（$PY），跳过 .ort 转换"
  fi

  size=$(du -sm "$out" | cut -f1)
  echo "    ${pair}: ${size} MB"
  total=$((total + size))
done

# 去掉占位文件，避免被当成资源
find "$DEST" -name ".gitkeep" -delete 2>/dev/null || true

echo "==> 模型总计 ${total} MB"
