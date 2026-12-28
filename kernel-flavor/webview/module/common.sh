#!/system/bin/sh
# Shared by the boot scripts of the module
# shellcheck disable=SC2034 # used by the scripts that source this
DIR=/data/adb/webview-swap
APKS=$DIR/apk
LIBRARIES=$DIR/library
TARGET=/product/app/WebViewGoogle
PACKAGE=com.google.android.webview
LOG=$DIR/last.log

log() {
  echo "$(date '+%F %T') $*" >> "$LOG"
}

has_apks() {
  [ -n "$(find "$1" -maxdepth 1 -type f -name '*.apk' 2> /dev/null | head -n 1)" ]
}

# Changes whenever the APKs in $APKS are replaced
apks_id() {
  find "$APKS" -maxdepth 1 -type f -name '*.apk' -exec sha256sum {} + | sort | sha256sum | cut -d' ' -f1
}

is_swapped() {
  grep -q " $TARGET " /proc/self/mountinfo
}
