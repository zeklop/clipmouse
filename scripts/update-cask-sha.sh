#!/usr/bin/env bash
# Обновляет версию и SHA-256 в cask и установщике по одному образу релиза.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
DMG=".build/ClipMouse-$VERSION.dmg"
[ -f "$DMG" ] || { echo "Не найден $DMG" >&2; exit 1; }
SHA=$(shasum -a 256 "$DMG" | cut -d' ' -f1)
CASK=Casks/clipmouse.rb
INSTALL=docs/install.sh
for field in "  version " "  sha256 "; do
  [ "$(grep -c "^$field" "$CASK")" = 1 ] || exit 1
done
for field in VERSION EXPECTED_SHA256; do
  [ "$(grep -c "^$field=" "$INSTALL")" = 1 ] || exit 1
done
sed -i '' -e "s/^  version .*/  version \"$VERSION\"/" -e "s/^  sha256 .*/  sha256 \"$SHA\"/" "$CASK"
sed -i '' -e "s/^VERSION=.*/VERSION=\"$VERSION\"/" -e "s/^EXPECTED_SHA256=.*/EXPECTED_SHA256=\"$SHA\"/" "$INSTALL"
grep -Fx "  version \"$VERSION\"" "$CASK"
grep -Fx "  sha256 \"$SHA\"" "$CASK"
grep -Fx "VERSION=\"$VERSION\"" "$INSTALL"
grep -Fx "EXPECTED_SHA256=\"$SHA\"" "$INSTALL"
