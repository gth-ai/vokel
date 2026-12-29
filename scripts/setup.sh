#!/usr/bin/env bash
set -euo pipefail

# Reproducibly fetches upstream TinyASR models (HuggingFace) and builds
# Frameworks/TinyASR.xcframework for iOS arm64 + iOS Simulator arm64.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TINYASR_REPO="https://github.com/dkaraush/tinyasr.git"
TINYASR_REV="c2e03f2"
HF_BASE="https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models"

MODELS_DIR="$ROOT/App/Resources/models"
VENDOR_DIR="$ROOT/vendor/tinyasr"
FRAMEWORK_OUT="$ROOT/Frameworks/TinyASR.xcframework"
HEADERS_DIR="$ROOT/Frameworks/headers"

mkdir -p "$MODELS_DIR" "$ROOT/vendor" "$ROOT/Frameworks"

echo "==> 1/3 Downloading upstream TinyASR INT4 models (~77 MB uncompressed)..."
MODELS=(
  "en-es-it-pt.tzf"
  "fr-de.tzf"
  "silero_vad.onnx"
  "tinylid.bin"
  "tinypar.tpar"
)

for model in "${MODELS[@]}"; do
  if [[ -f "$MODELS_DIR/$model" ]]; then
    echo "    [ok] $model already present"
    continue
  fi
  echo "    Downloading $model.gz..."
  curl -fL --retry 3 "$HF_BASE/$model.gz" -o "$MODELS_DIR/$model.gz"
  gunzip -f "$MODELS_DIR/$model.gz"
done

if [[ -d "$FRAMEWORK_OUT" && "${FORCE_REBUILD:-0}" != "1" ]]; then
  echo "==> 2/3 TinyASR.xcframework already exists (set FORCE_REBUILD=1 to rebuild)."
else
  echo "==> 2/3 Building TinyASR static libraries for iOS + Simulator..."
  if [[ ! -d "$VENDOR_DIR/.git" ]]; then
    git clone --filter=blob:none "$TINYASR_REPO" "$VENDOR_DIR"
  fi
  git -C "$VENDOR_DIR" fetch --depth 1 origin "$TINYASR_REV" || true
  git -C "$VENDOR_DIR" checkout "$TINYASR_REV"

  rustup target add aarch64-apple-ios aarch64-apple-ios-sim

  export IPHONEOS_DEPLOYMENT_TARGET="26.0"
  (
    cd "$VENDOR_DIR"
    cargo build --release --features c-api --target aarch64-apple-ios
    cargo build --release --features c-api --target aarch64-apple-ios-sim
  )

  rm -rf "$FRAMEWORK_OUT"
  xcodebuild -create-xcframework \
    -library "$VENDOR_DIR/target/aarch64-apple-ios/release/libtinyasr.a" \
    -headers "$HEADERS_DIR" \
    -library "$VENDOR_DIR/target/aarch64-apple-ios-sim/release/libtinyasr.a" \
    -headers "$HEADERS_DIR" \
    -output "$FRAMEWORK_OUT"
fi

echo "==> 3/3 Generating Vokel.xcodeproj with XcodeGen..."
if command -v xcodegen >/dev/null 2>&1; then
  (cd "$ROOT" && xcodegen generate)
else
  echo "    XcodeGen not found. Install with: brew install xcodegen"
fi

echo "Done! Open Vokel.xcodeproj in Xcode, pick your Team in Signing & Capabilities, and press Cmd+R."
