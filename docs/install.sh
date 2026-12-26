#!/usr/bin/env bash
# ClipMouse — быстрый установщик для macOS (Apple Silicon).
# После проверки файла выполните bash install.sh.
set -euo pipefail

APP_NAME="ClipMouse"
BUNDLE_ID="dev.zeklop.clipmouse"
VERSION="0.2.5"
MINIMUM_MACOS="26"
DMG_URL="https://github.com/zeklop/clipmouse/releases/download/v${VERSION}/ClipMouse-${VERSION}.dmg"
EXPECTED_SHA256="cc5f3f0f649995eaa360591c5751e00ce72b791422f876a093c3cd4eeef261be"
# Проверяем копию на том же томе, прежде чем заменять установленный бандл.
APP_DIR="/Applications"
DEST_APP="$APP_DIR/$APP_NAME.app"
TMP_DIR=
STAGE=
COMMITTED=0
fail() { printf '%s\n' "$1" >&2; exit 1; }

cleanup() {
  if [ -n "$STAGE" ]; then
    if [ "$COMMITTED" = 0 ] && [ -d "$STAGE/previous.app" ]; then
      if [ ! -e "$DEST_APP" ] && [ ! -L "$DEST_APP" ]; then
        /bin/mv "$STAGE/previous.app" "$DEST_APP" || true
      fi
      if [ -d "$STAGE/previous.app" ]; then
        echo "Предыдущая версия сохранена в $STAGE/previous.app" >&2
        STAGE=
      fi
    fi
    if [ -n "$STAGE" ]; then /bin/rm -rf "$STAGE"; fi
  fi
  if [ -n "$TMP_DIR" ]; then
    if [ -d "$TMP_DIR/mount" ]; then
      /usr/bin/hdiutil detach "$TMP_DIR/mount" >/dev/null 2>&1 || true
    fi
    /bin/rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || fail "Нужен Mac с процессором Apple Silicon."
OS_VERSION="$(/usr/bin/sw_vers -productVersion)"
[ "${OS_VERSION%%.*}" -ge "$MINIMUM_MACOS" ] || fail "Требуется macOS $MINIMUM_MACOS или новее."
[ -w "$APP_DIR" ] || fail "Нет прав на запись в $APP_DIR. Установите приложение из DMG через Finder."

if [ "$#" = 3 ] && [ "$1" = --local ]; then
  SOURCE_APP="$2"
  VERSION="$3"
elif [ "$#" = 0 ]; then
  TMP_DIR="$(/usr/bin/mktemp -d -t clipmouse-install)"
  DMG_FILE="$TMP_DIR/$APP_NAME.dmg"
  echo "Скачиваю ClipMouse ${VERSION}…"
  /usr/bin/curl --fail --location --silent --show-error --retry 3 \
    --connect-timeout 15 "$DMG_URL" --output "$DMG_FILE"
  SHA="$(/usr/bin/shasum -a 256 "$DMG_FILE" | /usr/bin/awk '{print $1}')"
  [ "$SHA" = "$EXPECTED_SHA256" ] || fail "Контрольная сумма SHA-256 не совпала."
  /usr/bin/hdiutil attach "$DMG_FILE" -nobrowse -readonly -mountpoint "$TMP_DIR/mount" >/dev/null
  SOURCE_APP="$TMP_DIR/mount/$APP_NAME.app"
else
  fail "Используйте установщик без аргументов или make install."
fi

bundle_id() { /usr/bin/plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist"; }
[ -d "$SOURCE_APP" ] && [ ! -L "$SOURCE_APP" ] || fail "Не найден бандл приложения."
STAGE="$(/usr/bin/mktemp -d "$APP_DIR/.ClipMouse.XXXXXXXX")"
NEW="$STAGE/$APP_NAME.app"
/usr/bin/ditto "$SOURCE_APP" "$NEW"
[ "$(bundle_id "$NEW")" = "$BUNDLE_ID" ] || fail "Неверный идентификатор приложения."
[ "$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$NEW/Contents/Info.plist")" = "$VERSION" ] || fail "Неверная версия."
[ -x "$NEW/Contents/MacOS/$APP_NAME" ] || fail "Нет исполняемого файла."
/usr/bin/codesign --verify --strict "$NEW"

[ ! -L "$DEST_APP" ] || fail "По пути установки находится символическая ссылка."
if /usr/bin/pgrep -x "$APP_NAME" >/dev/null; then
  fail "Закройте ClipMouse через меню и повторите установку."
fi
if [ -e "$DEST_APP" ]; then
  [ "$(bundle_id "$DEST_APP")" = "$BUNDLE_ID" ] || fail "По пути установки уже находится другое приложение."
  /bin/mv "$DEST_APP" "$STAGE/previous.app"
fi
/bin/mv "$NEW" "$DEST_APP"
COMMITTED=1
echo "Установлен ClipMouse $VERSION. Откройте его в Finder из папки «Программы»."
