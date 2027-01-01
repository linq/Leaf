#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
if (( $# > 0 )); then
  if [[ $# != 1 || ! $1 =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Usage: $0 [vMAJOR.MINOR.PATCH]" >&2
    exit 2
  fi
  version=${1#v}
  set -- "MARKETING_VERSION=$version" "CURRENT_PROJECT_VERSION=${GITHUB_RUN_NUMBER:-1}"
fi

xcodebuild -quiet -project Leaf.xcodeproj -scheme Leaf -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath DerivedData \
  -disableAutomaticPackageResolution "$@" build

app=DerivedData/Build/Products/Release/Leaf.app
built_version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
built_build=$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")
if [[ -n "${version:-}" && "$built_version" != "$version" ]]; then
  echo "Expected version $version, got $built_version" >&2
  exit 1
fi

check_universal_archs() {
  local name="$1"
  local binary="$2"
  local archs
  archs=$(lipo -archs "$binary")
  for arch in arm64 x86_64; do
    if [[ " $archs " != *" $arch "* ]]; then
      echo "$name is missing $arch (built: $archs)" >&2
      exit 1
    fi
  done
}

check_universal_archs "Leaf" "$app/Contents/MacOS/Leaf"

appex="$app/Contents/PlugIns/LeafQuickLook.appex"
if [[ ! -d "$appex" ]]; then
  echo "Missing embedded Quick Look extension at $appex" >&2
  exit 1
fi
appex_version=$(plutil -extract CFBundleShortVersionString raw "$appex/Contents/Info.plist")
appex_build=$(plutil -extract CFBundleVersion raw "$appex/Contents/Info.plist")
if [[ "$appex_version" != "$built_version" || "$appex_build" != "$built_build" ]]; then
  echo "LeafQuickLook version ($appex_version/$appex_build) does not match Leaf ($built_version/$built_build)" >&2
  exit 1
fi
check_universal_archs "LeafQuickLook" "$appex/Contents/MacOS/LeafQuickLook"
codesign --verify --deep --strict --verbose "$app"

archive="Leaf-$built_version-macOS-universal.zip"
mkdir -p DerivedData/dist
ditto -c -k --keepParent --sequesterRsrc "$app" "DerivedData/dist/$archive"
cd DerivedData/dist
shasum -a 256 "$archive" > "$archive.sha256"
shasum -a 256 -c "$archive.sha256"
