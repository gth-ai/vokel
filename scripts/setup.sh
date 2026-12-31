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

echo "==> 1b/3 Downloading pinned CoreML speaker diarization models (~13.7 MB, PyAnnote 3.0 + WeSpeaker INT8)..."
python3 - "$MODELS_DIR" <<'PY'
import hashlib, os, pathlib, sys, urllib.request

models_dir = pathlib.Path(sys.argv[1]).resolve()
repo = "FluidInference/speaker-diarization-coreml"
revision = "7eab74f3463c736418d0eb10296261ae581146c9"

# Pinned file manifest with exact SHA-256 digests and byte lengths.
PINNED_FILES = {
    "pyannote_segmentation.mlmodelc/analytics/coremldata.bin": (243, "b379db0541b35344a34bb7540783ae704c11599bbed5aa8bbbda11c20ad215ee"),
    "pyannote_segmentation.mlmodelc/coremldata.bin": (316, "4a450ea1b053b9eb7eef0cab6971018076600840c7e246d064e7c5387f456c98"),
    "pyannote_segmentation.mlmodelc/metadata.json": (1763, "44e1fa36d6abafacf688beccad99f7569394248d8bb41545829997c67668c08c"),
    "pyannote_segmentation.mlmodelc/model.mil": (29490, "97f2dec6f83e80bf4247b98e13c2dde19f92c05820ef08068bbf554488d70bdd"),
    "pyannote_segmentation.mlmodelc/weights/weight.bin": (5734720, "0266f4ad4d843ecf31ef9220ad6b80616b3ec64a4404b64f3ea0371554e236ec"),
    "wespeaker_int8.mlmodelc/analytics/coremldata.bin": (243, "d2b1fcde6121aea3ff0e14c1dc50d09dacb0314a2e89156353c31804230a422f"),
    "wespeaker_int8.mlmodelc/coremldata.bin": (359, "6feb2472a71fa9d8a84020c85206138a4f6261c565c9884bf518d59dd5838da7"),
    "wespeaker_int8.mlmodelc/metadata.json": (2738, "ddc4858b4051254098015cd0b97080149839d697faf7b036f933190e70b26758"),
    "wespeaker_int8.mlmodelc/model.mil": (706900, "2850f775d6ba659f01f616fed77ce6a45a25de3eb7e4bf3a4b07b658be4e13dd"),
    "wespeaker_int8.mlmodelc/weights/weight.bin": (7243904, "34004f6798d35cad7071e2fdc67e63faaa782f53697e1cb49bcb452cf81ae151"),
}

def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()

for rel, (expected_size, expected_sha) in PINNED_FILES.items():
    dest = (models_dir / rel).resolve()
    try:
        dest.relative_to(models_dir)
    except ValueError:
        raise SystemExit(f"Unsafe relative path rejected: {rel}")

    if dest.exists() and dest.stat().st_size == expected_size and sha256_file(dest) == expected_sha:
        continue

    dest.parent.mkdir(parents=True, exist_ok=True)
    raw_url = f"https://huggingface.co/{repo}/resolve/{revision}/{rel}"
    tmp = dest.with_name(dest.name + ".part")
    print(f"    Downloading {rel}...")
    try:
        with urllib.request.urlopen(raw_url, timeout=60) as resp, tmp.open("wb") as out:
            h = hashlib.sha256()
            written = 0
            while True:
                block = resp.read(65536)
                if not block:
                    break
                out.write(block)
                h.update(block)
                written += len(block)
        actual_sha = h.hexdigest()
        if written != expected_size or actual_sha != expected_sha:
            raise SystemExit(
                f"Integrity mismatch for {rel}: got size={written} sha={actual_sha}, "
                f"expected size={expected_size} sha={expected_sha}"
            )
        os.replace(tmp, dest)
    except Exception:
        if tmp.exists():
            tmp.unlink()
        raise

print("    [ok] pyannote_segmentation.mlmodelc & wespeaker_int8.mlmodelc verified (SHA-256)")
PY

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
