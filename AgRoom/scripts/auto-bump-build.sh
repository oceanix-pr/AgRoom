#!/bin/zsh
# Automatically increment the build number before each Xcode / xcodebuild build.
# - Debug builds update Config/Version.local.xcconfig (gitignored, zero Git noise).
# - Release/Archive builds update Config/Version.xcconfig (tracked release source of truth).
# Set AGROOM_SKIP_AUTO_BUMP=1 to opt out (e.g. scripts/package.sh with a staged version, or CI).
set -euo pipefail

if [[ "${AGROOM_SKIP_AUTO_BUMP:-0}" == "1" ]]; then
  exit 0
fi

if [[ "${XCODE_RUNNING_FOR_PREVIEWS:-0}" == "1" ]]; then
  exit 0
fi

case "${ACTION:-build}" in
  clean|indexbuild)
    exit 0 ;;
esac

PROJECT_ROOT="${0:A:h}/.."
PYTHON="${PYTHON3:-/usr/bin/python3}"

if [[ "${CONFIGURATION:-Debug}" == "Release" ]]; then
  mode=build
  if [[ "${ACTION:-build}" == install ]]; then mode=patch; fi
  "$PYTHON" "${PROJECT_ROOT}/scripts/version.py" bump "$mode" >/dev/null
else
  "$PYTHON" "${PROJECT_ROOT}/scripts/version.py" bump-local >/dev/null
fi
