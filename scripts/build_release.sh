#!/usr/bin/env bash
# ==============================================================================
# Local macOS Unsigned IPA Builder for iReloc
#
# Compiles the unsigned Release .ipa via Xcode into build/iReloc-v<VERSION>.ipa.
# Optionally overrides MARKETING_VERSION & CURRENT_PROJECT_VERSION at build time
# without mutating tracked repository files.
#
# Usage:
#   ./scripts/build_release.sh
#   ./scripts/build_release.sh --version 1.2.0 --build 11
# ==============================================================================

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT_YML="$ROOT_DIR/project.yml"
BUILD_DIR="$ROOT_DIR/build"
DERIVED_DATA="$BUILD_DIR/DerivedData"
APP_BUNDLE="$DERIVED_DATA/Build/Products/Release-iphoneos/iReloc.app"

OVERRIDE_VERSION=""
OVERRIDE_BUILD=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --version requires a value." >&2
        exit 2
      fi
      OVERRIDE_VERSION="${2#v}"
      shift 2
      ;;
    --build)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --build requires a value." >&2
        exit 2
      fi
      OVERRIDE_BUILD="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '2,13p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -n "$OVERRIDE_VERSION" ]] && ! [[ "$OVERRIDE_VERSION" =~ ^[0-9]+(\.[0-9]+)*(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "Error: Invalid --version format: $OVERRIDE_VERSION" >&2
  exit 2
fi

if [[ -n "$OVERRIDE_BUILD" ]] && ! [[ "$OVERRIDE_BUILD" =~ ^[0-9]+$ ]]; then
  echo "Error: Invalid --build format (expected integer): $OVERRIDE_BUILD" >&2
  exit 2
fi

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

if [[ ! -f "$PROJECT_YML" ]]; then
  echo "Error: Missing project.yml at $PROJECT_YML" >&2
  exit 1
fi

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "Error: xcodegen is required to generate iReloc.xcodeproj. Install with: brew install xcodegen" >&2
  exit 1
fi

read -r DEFAULT_VERSION DEFAULT_BUILD < <(
  /usr/bin/python3 - "$PROJECT_YML" <<'PY'
import re, sys
from pathlib import Path
text = Path(sys.argv[1]).read_text(encoding="utf-8")
m_ver = re.search(r'^\s*MARKETING_VERSION:\s*"?([^"\n]+)"?\s*$', text, re.M)
m_bld = re.search(r'^\s*CURRENT_PROJECT_VERSION:\s*"?([^"\n]+)"?\s*$', text, re.M)
if not m_ver or not m_bld:
    raise SystemExit("Missing MARKETING_VERSION or CURRENT_PROJECT_VERSION in project.yml")
print(m_ver.group(1).strip(), m_bld.group(1).strip())
PY
)

VERSION="${OVERRIDE_VERSION:-$DEFAULT_VERSION}"
BUILD_NUM="${OVERRIDE_BUILD:-$DEFAULT_BUILD}"
IPA_NAME="iReloc-v${VERSION}.ipa"
IPA_PATH="$BUILD_DIR/$IPA_NAME"

echo "==> Building iReloc v${VERSION} (build ${BUILD_NUM})"
echo "==> Running xcodegen generate..."
(cd "$ROOT_DIR" && xcodegen generate)

echo "==> Compiling Release build (CODE_SIGNING_ALLOWED=NO)..."
xcodebuild build \
  -project "$ROOT_DIR/iReloc.xcodeproj" \
  -scheme iReloc \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath "$DERIVED_DATA" \
  -skipPackagePluginValidation \
  -skipMacroValidation \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD_NUM" \
  COMPILER_INDEX_STORE_ENABLE=NO \
  DEBUG_INFORMATION_FORMAT="${IRELOC_DEBUG_INFO_FORMAT:-dwarf}" \
  IRELOC_ALLOW_MISSING_MFI="${IRELOC_ALLOW_MISSING_MFI:-NO}" \
  CODE_SIGNING_ALLOWED=NO \
  -quiet

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "Error: Built app bundle not found at $APP_BUNDLE" >&2
  exit 1
fi

echo "==> Verifying Mach-O __TEXT,__text integrity seal..."
/usr/bin/python3 "$ROOT_DIR/scripts/seal_macho_integrity.py" --verify "$APP_BUNDLE/iReloc"

echo "==> Packaging $IPA_NAME..."
mkdir -p "$BUILD_DIR"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT
mkdir -p "$STAGE_DIR/Payload"
ditto "$APP_BUNDLE" "$STAGE_DIR/Payload/iReloc.app"
rm -f "$IPA_PATH" "${IPA_PATH}.sha256"
(cd "$STAGE_DIR" && zip -9qr "$IPA_PATH" Payload)

SHA256="$(shasum -a 256 "$IPA_PATH" | awk '{print $1}')"
printf '%s  %s\n' "$SHA256" "$IPA_NAME" > "${IPA_PATH}.sha256"
echo "==> Unsigned IPA ready: $IPA_PATH ($(du -h "$IPA_PATH" | awk '{print $1}'))"
echo "==> SHA-256: $SHA256"
