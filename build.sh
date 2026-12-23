#!/bin/sh
set -e
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
OUT=${1:-out}
mkdir -p "$OUT"
xcrun -sdk iphoneos clang -dynamiclib -arch arm64 \
  -miphoneos-version-min=15.0 -fobjc-arc \
  -isysroot "$SDK" \
  -install_name @executable_path/Frameworks/dokaTweak.dylib \
  -framework Foundation -framework UIKit \
  Tweak.m -o "$OUT/dokaTweak.dylib"
echo "built: $OUT/dokaTweak.dylib"
ls -lh "$OUT/dokaTweak.dylib"
