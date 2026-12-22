#!/usr/bin/env bash
# Builds the supertonic-3-ane model set (SupertonicANESpeechModel) from the upstream SuperTonic 3 ONNX release.
#   scripts/supertonic-ane/build.sh [onnx dir] [out dir]
# onnx dir: Supertone/supertonic-3's onnx/ folder (the `supertonic` pip package caches it in ~/.cache/supertonic3).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${1:-$HOME/.cache/supertonic3/onnx}"; OUT="${2:-$PWD/supertonic-3-ane}"
WORK="$(mktemp -d)"; cd "$WORK"
PY=(uv run --python 3.12 --with torch==2.5.1 --with onnx --with onnxsim --with onnx2torch --with coremltools==8.3 --with numpy python)
cp "$HERE"/*.py .
mkdir -p fixed; sed -i '' "s#^D = .*#D = \"$SRC/\"#" fixpad.py
"${PY[@]}" fixpad.py                                  # padding-invariant graphs -> fixed/
for B in 64 128 256; do
  PREC=32 SRC=fixed/ "${PY[@]}" convert.py duration_predictor $B $B --fast   # CPU, fp32
  PREC=32 SRC=fixed/ "${PY[@]}" convert.py text_encoder $B $B --fast         # CPU, fp32
  SRC=fixed/ "${PY[@]}" convert.py vector_estimator $B $B --fast             # Neural Engine, fp16
  SRC=fixed/ "${PY[@]}" convert.py vocoder $B $B --fast                      # Neural Engine, fp16
done
"${PY[@]}" multifn.py                                 # one multi-function package per network -> pkg/
mkdir -p "$OUT/coreml"
for p in duration_predictor text_encoder vector_estimator vocoder; do xcrun coremlcompiler compile pkg/$p.mlpackage "$OUT/coreml/"; done
cp "$SRC/unicode_indexer.json" "$SRC/tts.json" "$OUT/"; cp -R "$SRC/../voice_styles" "$OUT/"
[ -f "$SRC/../LICENSE" ] && cp "$SRC/../LICENSE" "$OUT/"
echo "built $OUT ($(du -sh "$OUT" | cut -f1))"
