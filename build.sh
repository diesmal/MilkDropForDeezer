#!/bin/bash
# Build the tweak (DZMilk.dylib + DZMilk.bundle) for iPhone into build/ios, or for Apple TV into build/tvos.
# Usage: ./build.sh [ios|tvos]
set -euo pipefail
cd "$(dirname "$0")"
platform=${1:-ios}
out=build/$platform
rm -rf "$out" && mkdir -p "$out/DZMilk.bundle"
common=(-arch arm64 -dynamiclib -fobjc-arc -O2 -Wall -Werror -install_name @rpath/DZMilk.dylib -o "$out/DZMilk.dylib"
  -framework Foundation -framework UIKit -framework AVFoundation -framework AudioToolbox -framework MediaPlayer
  -framework Security -framework QuartzCore -framework CoreGraphics)
cp LICENSE NOTICE web/*.min.js "$out/DZMilk.bundle/"
case $platform in
  ios)
    cp web/index.html "$out/DZMilk.bundle/"
    xcrun --sdk iphoneos clang -miphoneos-version-min=18.5 "${common[@]}" -framework WebKit DZMilk.m ;;
  tvos)
    cp tvos/tv.js tvos/tv-before.js "$out/DZMilk.bundle/"
    xcrun --sdk appletvos clang -mtvos-version-min=18.0 "${common[@]}" -framework JavaScriptCore -framework OpenGLES -framework Metal \
      tvos/DZMilkTV.m tvos/DZRender.m ;;
  *) echo "Usage: ./build.sh [ios|tvos]" >&2; exit 1 ;;
esac
echo "Built $out/DZMilk.dylib and $out/DZMilk.bundle"
