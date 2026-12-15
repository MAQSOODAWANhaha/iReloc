#!/usr/bin/env bash
set -euo pipefail

version=2.49.1
sha256=85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b
archive="${RUNNER_TEMP:?}/xcodegen.zip"

verify_archive() {
  printf '%s  %s\n' "$sha256" "$archive" | shasum -a 256 -c -
}

# Cache entries are immutable. Recover from a bad hit with a verified download.
if [[ ! -f "$archive" || -L "$archive" ]] || ! verify_archive; then
  rm -f "$archive"
  curl -fsSL --retry 2 --proto '=https' \
    "https://github.com/yonaskolb/XcodeGen/releases/download/$version/xcodegen.zip" \
    -o "$archive"
  verify_archive
fi

install_dir="$(mktemp -d "$RUNNER_TEMP/ireloc-xcodegen.XXXXXXXX")"
unzip -q "$archive" -d "$install_dir"
bin_dir="$install_dir/xcodegen/bin"
chmod +x "$bin_dir/xcodegen"
"$bin_dir/xcodegen" --version
echo "$bin_dir" >> "$GITHUB_PATH"
