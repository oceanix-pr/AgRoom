#!/bin/zsh
# Increment the release build number (and optionally marketing version) in Config/Version.xcconfig.
# Usage: ./bump_version.sh [build|patch|minor|major|X.Y.Z] [--dry-run]
set -euo pipefail
exec python3 "${0:A:h}/scripts/version.py" bump "$@"
