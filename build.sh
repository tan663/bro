#!/usr/bin/env bash
set -euo pipefail

SDK=$(xcrun --sdk iphoneos --show-sdk-path)
clang++ -arch arm64 -isysroot "$SDK" -miphoneos-version-min=14.0 \
  -std=c++20 -shared -fobjc-arc -O2 \
  -framework Foundation -framework UIKit -framework QuartzCore \
  -install_name @rpath/Tale.framework/Tale.dylib \
  -o TaleNew.dylib Tweak.mm

echo "Built TaleNew.dylib"
