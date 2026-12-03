#!/bin/zsh
# Local Release packaging. Public test builds require --distribution unnotarized-test.
set -euo pipefail
cd "${0:A:h}/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

DISTRIBUTION=development
BUMP=""
while (( $# )); do
  case "$1" in
    --distribution)
      (( $# >= 2 )) || { echo 'error: --distribution requires a mode' >&2; exit 1; }
      DISTRIBUTION="$2"; shift 2 ;;
    --bump)
      BUMP=build; shift
      if (( $# )) && [[ "$1" != --* ]]; then BUMP="$1"; shift; fi ;;
    -h|--help)
      echo 'Usage: scripts/package.sh [--bump [build|patch|minor|major|X.Y.Z]] [--distribution development|unnotarized-test]'
      echo 'Default: local development package. Public notarized distribution requires Developer ID and a separate notarization workflow.'
      exit 0 ;;
    *) echo 'error: unknown packaging option (use --help)' >&2; exit 1 ;;
  esac
done
case "$DISTRIBUTION" in
  development|unnotarized-test) ;;
  *) echo 'error: unsupported distribution; this script does not perform notarization' >&2; exit 1 ;;
esac

if [[ -n "$BUMP" ]]; then ./bump_version.sh "$BUMP"; fi
# Generate even without a bump: newly added sources and resources must be included.
xcodegen generate --quiet
python3 scripts/version.py check
cmp Package.resolved AgRoom.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved

DERIVED=.build/release
DIST=.build/dist
mkdir -p "$DIST"
STAGE=$(mktemp -d .build/package.XXXXXX)
trap 'rm -rf "$STAGE"' EXIT
LOG="$DIST/package-build.log"
echo 'Building the signed Release app...'
# Remap local paths before compiling; debug symbols and build logs stay local.
if ! xcodebuild -project AgRoom.xcodeproj -scheme AgRoom -configuration Release \
  -derivedDataPath "$DERIVED" -destination 'platform=macOS' \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  -onlyUsePackageVersionsFromResolvedFile \
  "AGROOM_DISTRIBUTION=$DISTRIBUTION" CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
  DEPLOYMENT_POSTPROCESSING=YES STRIP_INSTALLED_PRODUCT=YES STRIP_STYLE=non-global COPY_PHASE_STRIP=YES \
  "OTHER_SWIFT_FLAGS=\$(inherited) -debug-prefix-map $PWD=/AgRoom -file-prefix-map $PWD=/AgRoom" \
  "OTHER_CFLAGS=\$(inherited) -ffile-prefix-map=$PWD=/AgRoom" \
  build > "$LOG" 2>&1; then
  echo 'error: Release build failed; inspect .build/dist/package-build.log locally' >&2
  exit 1
fi
APP="$DERIVED/Build/Products/Release/AgRoom.app"
python3 scripts/version.py verify-app "$APP" --distribution "$DISTRIBUTION"
python3 scripts/release_privacy.py "$APP"
codesign --verify --deep --strict "$APP"
TARGET_BUILD_DIR="$PWD/$DERIVED/Build/Products/Release" CONTENTS_FOLDER_PATH=AgRoom.app/Contents \
  scripts/verify-script-runners.sh
TARGET_BUILD_DIR="$PWD/$DERIVED/Build/Products/Release" CONTENTS_FOLDER_PATH=AgRoom.app/Contents \
  scripts/verify-knowledge-runtime.sh

ditto "$APP" "$STAGE/AgRoom.app"
ln -s /Applications "$STAGE/Applications"
if [[ "$DISTRIBUTION" == unnotarized-test ]]; then
  cat > "$STAGE/README.txt" <<'NOTICE'
AgRoom — Unnotarized test build / 未公证测试版

This build is signed with Apple Development and has not been notarized by Apple.
macOS may block opening it. Install only if you trust the release source.
Requires macOS 15 or later. This package is for Apple Silicon (arm64).
Drag AgRoom.app to Applications. Do not replace it while recording or running tasks.

此版本使用 Apple Development 签名，未通过 Apple 公证，macOS 可能阻止打开。
仅在信任发布来源时安装。需要 macOS 15 或更新版本及 Apple Silicon 芯片。
将 AgRoom.app 拖入 Applications；录音或任务运行期间请勿替换应用。
NOTICE
fi
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$APP/Contents/Info.plist")
ARCH=$(lipo -archs "$APP/Contents/MacOS/AgRoom")
[[ "$ARCH" == arm64 ]] || { echo 'error: update the package architecture and installation notice before distributing this build' >&2; exit 1; }
NAME="AgRoom-$VERSION-$BUILD-macos-$ARCH-$DISTRIBUTION.dmg"
[[ ! -e "$DIST/$NAME" ]] || { echo 'error: this package already exists; increment the build before packaging again' >&2; exit 1; }
hdiutil create -volname "AgRoom $VERSION" -srcfolder "$STAGE" -format UDZO "$DIST/$NAME" > "$DIST/package-dmg.log"
hdiutil verify "$DIST/$NAME" > /dev/null
(cd "$DIST" && shasum -a 256 "$NAME" > "$NAME.sha256")
echo "Packaged: .build/dist/$NAME"
echo 'Before uploading: inspect the actual disk image and source history for credentials and private data.'
