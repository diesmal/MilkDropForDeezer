#!/bin/bash
# Build the tweak (DZMilk.dylib + DZMilk.bundle) into build/.
set -euo pipefail
cd "$(dirname "$0")"
rm -rf build && mkdir -p build
cp -R web build/DZMilk.bundle
cp LICENSE NOTICE build/DZMilk.bundle/
xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=18.5 -dynamiclib -fobjc-arc -O2 -Wall -Werror \
  -install_name @rpath/DZMilk.dylib -o build/DZMilk.dylib DZMilk.m \
  -framework Foundation -framework UIKit -framework WebKit -framework AVFoundation -framework AudioToolbox \
  -framework MediaPlayer -framework Security -framework QuartzCore -framework CoreGraphics
echo "Built build/DZMilk.dylib and build/DZMilk.bundle"
