#!/usr/bin/env bash
# ==============================================================================
# Local macOS Unsigned IPA Builder for iReloc
#
# Compiles the unsigned Release .ipa via Xcode into build/iReloc-v<VERSION>.ipa.
# Optionally overrides version & build number in project.yml and Info.plist.
#
# Usage:
#   ./scripts/build_release.sh
#   ./scripts/build_release.sh --version 1.2.0 --build 11
# ==============================================================================

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLIST_PATH="$ROOT_DIR/iReloc/Info.plist"
PROJECT_YML="$ROOT_DIR/project.yml"
BUILD_DIR="$ROOT_DIR/build"
DERIVED_DATA="$BUILD_DIR/DerivedData"
APP_BUNDLE="$DERIVED_DATA/Build/Products/Release-iphoneos/iReloc.app"

OVERRIDE_VERSION=""
OVERRIDE_BUILD=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) OVERRIDE_VERSION="${2#v}"; shift 2 ;;
    --build) OVERRIDE_BUILD="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,12p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]] || ! command -v xcodebuild >/dev/null 2>&1; then
  echo "Error: Compiling iOS IPA requires macOS with Xcode installed." >&2
  exit 1
fi

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  ACTIVE_DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
  if [[ "$ACTIVE_DEV_DIR" == *"CommandLineTools"* ]] || [[ -z "$ACTIVE_DEV_DIR" ]]; then
    for candidate in /Applications/Xcode.app/Contents/Developer /Applications/Xcode*.app/Contents/Developer; do
      if [[ -d "$candidate" ]]; then
        export DEVELOPER_DIR="$candidate"
        echo "==> Auto-selected DEVELOPER_DIR=$DEVELOPER_DIR"
        break
      fi
    done
  fi
fi

if ! xcodebuild -version >/dev/null 2>&1; then
  echo "Error: Full Xcode is required. Run: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
  exit 1
fi

# Sync version & build into Info.plist and project.yml if passed via CLI
if [[ -n "$OVERRIDE_VERSION" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $OVERRIDE_VERSION" "$PLIST_PATH"
  if [[ -f "$PROJECT_YML" ]]; then
    python3 - "$PROJECT_YML" "$OVERRIDE_VERSION" <<'PY'
import re, sys
from pathlib import Path
p = Path(sys.argv[1])
txt = re.sub(r'(CFBundleShortVersionString:\s*)"[^"]*"', rf'\1"{sys.argv[2]}"', p.read_text(encoding="utf-8"), count=1)
p.write_text(txt, encoding="utf-8")
PY
  fi
fi

if [[ -n "$OVERRIDE_BUILD" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $OVERRIDE_BUILD" "$PLIST_PATH"
  if [[ -f "$PROJECT_YML" ]]; then
    python3 - "$PROJECT_YML" "$OVERRIDE_BUILD" <<'PY'
import re, sys
from pathlib import Path
p = Path(sys.argv[1])
txt = re.sub(r'(CFBundleVersion:\s*)"[^"]*"', rf'\1"{sys.argv[2]}"', p.read_text(encoding="utf-8"), count=1)
p.write_text(txt, encoding="utf-8")
PY
  fi
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST_PATH")"
BUILD_NUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST_PATH")"
IPA_NAME="iReloc-v${VERSION}.ipa"
IPA_PATH="$BUILD_DIR/$IPA_NAME"

echo "==> Building iReloc v${VERSION} (build ${BUILD_NUM})"

if command -v xcodegen >/dev/null 2>&1 && [[ -f "$PROJECT_YML" ]]; then
  echo "==> Running xcodegen generate..."
  (cd "$ROOT_DIR" && xcodegen generate)
fi

echo "==> Compiling Release build (CODE_SIGNING_ALLOWED=NO)..."
xcodebuild build \
  -project "$ROOT_DIR/iReloc.xcodeproj" \
  -scheme iReloc \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  -quiet

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "Error: Built app bundle not found at $APP_BUNDLE" >&2
  exit 1
fi

echo "==> Packaging $IPA_NAME (Mach-O __TEXT,__text already sealed by Xcode postBuildScripts)..."
mkdir -p "$BUILD_DIR"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT
mkdir -p "$STAGE_DIR/Payload"
ditto "$APP_BUNDLE" "$STAGE_DIR/Payload/iReloc.app"
rm -f "$IPA_PATH"
(cd "$STAGE_DIR" && zip -qr "$IPA_PATH" Payload)

SHA256="$(shasum -a 256 "$IPA_PATH" | awk '{print $1}')"
echo "==> Unsigned IPA ready: $IPA_PATH ($(du -h "$IPA_PATH" | awk '{print $1}'))"
echo "==> SHA-256: $SHA256"
