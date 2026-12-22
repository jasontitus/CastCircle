#!/usr/bin/env bash
# Assemble the two ONNX Runtime pods from Microsoft's NuGet package and tagged
# source, for machines that cannot download them from download.onnxruntime.ai
# (seen on CI in December 2026: the server presented the wrong certificate).
#
# Usage: export CASTCIRCLE_ORT_PODS="$(scripts/ci/prepare-ort-pods.sh <new dir>)"
# then build. ios/Podfile uses the folder only while that variable is set.
# `pod install` then rewrites Podfile.lock: do not commit that change.
set -euo pipefail
cd "$(dirname "$0")/../.."
DEST=${1:?usage: prepare-ort-pods.sh <new directory>}

VERSION=1.26.0
SOURCE_COMMIT=8c546c37b43caaca1fa25db430dab94b901cf277
NUPKG_SHA256=50cc3772668f04b8373ad65a36793f94699bc4e818f6e691fc68f1578c38ce42
C_SPEC=https://raw.githubusercontent.com/CocoaPods/Specs/master/Specs/3/a/a/onnxruntime-c/$VERSION/onnxruntime-c.podspec.json
OBJC_SPEC=https://raw.githubusercontent.com/CocoaPods/Specs/master/Specs/8/2/b/onnxruntime-objc/$VERSION/onnxruntime-objc.podspec.json

grep -q "onnxruntime-c ($VERSION)" ios/Podfile.lock || {
  echo "✗ ios/Podfile.lock does not use ONNX Runtime $VERSION; update this script" >&2
  exit 1
}

mkdir "$DEST"
DEST=$(cd "$DEST" && pwd)
mkdir "$DEST/onnxruntime-c" "$DEST/work"

{
  curl -fsSL --retry 3 -o "$DEST/work/ort.nupkg" \
    "https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/$VERSION/microsoft.ml.onnxruntime.$VERSION.nupkg"
  echo "$NUPKG_SHA256  $DEST/work/ort.nupkg" | shasum -a 256 -c -
  unzip -q "$DEST/work/ort.nupkg" runtimes/ios/native/onnxruntime.xcframework.zip LICENSE -d "$DEST/work"
  unzip -q "$DEST/work/runtimes/ios/native/onnxruntime.xcframework.zip" -d "$DEST/onnxruntime-c"
  cp "$DEST/work/LICENSE" "$DEST/onnxruntime-c/LICENSE"
  cp -R "$DEST/onnxruntime-c/onnxruntime.xcframework/ios-arm64/onnxruntime.framework/Headers" \
    "$DEST/onnxruntime-c/Headers"
  curl -fsSL --retry 3 -o "$DEST/onnxruntime-c/onnxruntime-c.podspec.json" "$C_SPEC"

  git init -q "$DEST/onnxruntime-objc"
  git -C "$DEST/onnxruntime-objc" sparse-checkout set objectivec
  git -C "$DEST/onnxruntime-objc" fetch -q --depth 1 --filter=blob:none \
    https://github.com/microsoft/onnxruntime.git "$SOURCE_COMMIT"
  git -C "$DEST/onnxruntime-objc" remote add origin https://github.com/microsoft/onnxruntime.git
  git -C "$DEST/onnxruntime-objc" config remote.origin.promisor true
  git -C "$DEST/onnxruntime-objc" checkout -q "$SOURCE_COMMIT"
  curl -fsSL --retry 3 -o "$DEST/onnxruntime-objc/onnxruntime-objc.podspec.json" "$OBJC_SPEC"
} >&2

echo "$DEST"
