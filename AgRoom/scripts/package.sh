#!/bin/zsh
# Local Release packaging. Public test builds require --distribution unnotarized-test.
set -euo pipefail
cd "${0:A:h}/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

DISTRIBUTION=development
BUMP="patch"
while (( $# )); do
  case "$1" in
    --distribution)
      (( $# >= 2 )) || { echo 'error: --distribution requires a mode' >&2; exit 1; }
      DISTRIBUTION="$2"; shift 2 ;;
    --bump)
      BUMP=patch; shift
      if (( $# )) && [[ "$1" != --* ]]; then BUMP="$1"; shift; fi ;;
    --no-bump)
      BUMP=""; shift ;;
    -h|--help)
      echo 'Usage: scripts/package.sh [--bump [build|patch|minor|major|X.Y.Z] | --no-bump] [--distribution development|unnotarized-test]'
      echo 'Default: auto-increment patch version and build number for a local development package. Public notarized distribution requires Developer ID and a separate notarization workflow.'
      exit 0 ;;
    *) echo 'error: unknown packaging option (use --help)' >&2; exit 1 ;;
  esac
done
case "$DISTRIBUTION" in
  development|unnotarized-test) ;;
  *) echo 'error: unsupported distribution; this script does not perform notarization' >&2; exit 1 ;;
esac

# All packages share one build tree. Keep concurrent invocations from mixing outputs.
mkdir -p .build/dist
zmodload zsh/system
touch .build/package.lock
zsystem flock -t 0 -f lockfd .build/package.lock || { echo 'error: packaging already in progress' >&2; exit 1; }
# Generate even without a bump: newly added sources and resources must be included.
xcodegen generate --quiet
PLAN=$(python3 scripts/package_update.py plan --distribution "$DISTRIBUTION" --bump "$BUMP")
read -r VERSION BUILD <<< "$PLAN"
NAME="AgRoom-$VERSION-$BUILD-macos-arm64-$DISTRIBUTION.dmg"
[[ ! -e ".build/dist/$NAME" ]] || { echo 'error: package already exists; increment the build' >&2; exit 1; }
cmp Package.resolved AgRoom.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved

DERIVED=.build/release
DIST=.build/dist
TEMP_DIR=$(mktemp -d .build/package.XXXXXX)
trap 'rm -rf "$TEMP_DIR"' EXIT
STAGE="$TEMP_DIR/image"
mkdir "$STAGE"
TOOLS="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin"
if [[ ! -x "$TOOLS/generate_keys" || ! -x "$TOOLS/sign_update" ]]; then
  xcodebuild -resolvePackageDependencies -project AgRoom.xcodeproj -scheme AgRoom \
    -derivedDataPath "$DERIVED" -onlyUsePackageVersionsFromResolvedFile > "$DIST/package-resolve.log" 2>&1 || {
    echo 'error: see .build/dist/package-resolve.log' >&2; exit 1
  }
fi
KEY=$(python3 scripts/package_update.py key --distribution "$DISTRIBUTION" --tools "$TOOLS")
LOG="$DIST/package-build.log"
echo 'Building the signed Release app...'
# Remap local paths before compiling; debug symbols and build logs stay local.
if ! env AGROOM_SKIP_AUTO_BUMP=1 xcodebuild -project AgRoom.xcodeproj -scheme AgRoom -configuration Release \
  -derivedDataPath "$DERIVED" -destination 'platform=macOS' \
  AGROOM_SKIP_AUTO_BUMP=1 "MARKETING_VERSION=$VERSION" "CURRENT_PROJECT_VERSION=$BUILD" \
  "AGROOM_UPDATE_PUBLIC_KEY=$KEY" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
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
python3 scripts/version.py verify-app "$APP" --distribution "$DISTRIBUTION" --planned-bump "$BUMP"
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
ARCH=$(lipo -archs "$APP/Contents/MacOS/AgRoom")
[[ "$ARCH" == arm64 ]] || { echo 'error: update the package architecture and installation notice before distributing this build' >&2; exit 1; }
hdiutil create -volname "AgRoom $VERSION" -srcfolder "$STAGE" -format UDZO "$TEMP_DIR/$NAME" > "$DIST/package-dmg.log"
hdiutil verify "$TEMP_DIR/$NAME" > /dev/null
(cd "$TEMP_DIR" && shasum -a 256 "$NAME" > "$NAME.sha256")
python3 scripts/package_update.py finish --tools "$TOOLS" --app "$STAGE/AgRoom.app" \
  --distribution "$DISTRIBUTION" --bump "$BUMP" --dmg "$TEMP_DIR/$NAME"
echo "Packaged: .build/dist/$NAME"
if [[ "$DISTRIBUTION" == unnotarized-test ]]; then
  echo "Signed feed: .build/dist/${NAME%.dmg}.appcast.xml (publish unchanged at updates:stable/appcast.xml after uploading the DMG)"
fi
echo 'Before uploading: inspect the actual disk image and source history for credentials and private data.'
