#!/bin/bash
# Add the tweak to a decrypted Deezer IPA for iPhone or Apple TV (detected from the file). The result still has to be signed.
# Usage: ./build-ipa.sh /path/to/Deezer.ipa
set -euo pipefail
IPA=${1:?Usage: ./build-ipa.sh /path/to/Deezer.ipa}
[[ -f "$IPA" ]] || { echo "error: $IPA not found" >&2; exit 1; }
IPA="$(cd "$(dirname "$IPA")" && pwd)/$(basename "$IPA")"
command -v cyan >/dev/null || { echo "error: cyan not found, see README.md" >&2; exit 1; }
cd "$(dirname "$0")"

plist=$(mktemp); trap 'rm -f "$plist"' EXIT
unzip -p "$IPA" 'Payload/*.app/Info.plist' > "$plist" || { echo "error: not a valid IPA" >&2; exit 1; }
id=$(plutil -extract CFBundleIdentifier raw "$plist")
version=$(plutil -extract CFBundleShortVersionString raw "$plist")
[[ "$id" == com.deezer.Deezer* ]] || { echo "error: expected Deezer, found $id" >&2; exit 1; }

platform=ios; suffix=""
[[ "$(plutil -extract CFBundleSupportedPlatforms.0 raw "$plist")" == AppleTVOS ]] && { platform=tvos; suffix="_AppleTV"; }

./build.sh "$platform"
mkdir -p packages
out="packages/MilkDropForDeezer_$(cat VERSION)_Deezer_${version}${suffix}.ipa"
# -e: app extensions need Deezer's own app group, which a re-signed app cannot use.
cyan -i "$IPA" -o "$out" -f "build/$platform/DZMilk.dylib" "build/$platform/DZMilk.bundle" -l Info-additions.plist -e --overwrite
echo "Unsigned IPA: $out"
