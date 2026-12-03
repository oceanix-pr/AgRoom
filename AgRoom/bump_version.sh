#!/bin/zsh
# Increment the build, optionally advance the release version, and regenerate Xcode.
# Usage: ./bump_version.sh [build|patch|minor|major|X.Y.Z] [--dry-run]
set -euo pipefail
exec python3 "${0:A:h}/scripts/version.py" bump "$@"
