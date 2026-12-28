#!/system/bin/sh
# What needs the package manager, so after boot:
# - Installs the libraries from /data/adb/webview-swap/library. A WebView that needs one (Google's needs its
#   Trichrome library in exactly its own version) is only accepted by the package manager once it is installed.
# - Once per set of APKs: removes an update that was installed on top of the WebView that was there before.
#   It would otherwise stay the active one, the system only prefers a system app that is newer.
MODDIR=${0%/*}
. "$MODDIR/common.sh"

while [ "$(getprop sys.boot_completed)" != 1 ]; do sleep 2; done
is_swapped || exit 0

if has_apks "$LIBRARIES"; then
  for apk in "$LIBRARIES"/*.apk; do
    # pm reads the APK as system_server, which may not read /data/adb: hand it over through stdin
    # shellcheck disable=SC2094 # reads $apk, writes a different file $LOG
    if pm install -r -S "$(stat -c %s "$apk")" < "$apk" >> "$LOG" 2>&1; then
      log "Installed library $apk"
    else
      log "Installing library $apk failed (fine if this very version is installed already)"
    fi
  done
fi

id=$(apks_id)
if [ "$(cat "$DIR/swapped-id" 2> /dev/null)" != "$id" ]; then
  if pm path "$PACKAGE" 2> /dev/null | grep -q '^package:/data/'; then
    log "Removing the update on top of the previous $PACKAGE: $(pm uninstall-system-updates "$PACKAGE" 2>&1)"
  fi
  echo "$id" > "$DIR/swapped-id"
fi

if pm path "$PACKAGE" 2> /dev/null | grep -q "^package:$TARGET/"; then
  log "$PACKAGE is the one from $APKS: $(dumpsys package "$PACKAGE" | grep -m1 versionName | tr -d ' ')"
else
  log "$PACKAGE is not (yet) the one from $APKS, package manager says: $(pm path "$PACKAGE" 2>&1 | head -n 1)." \
    "If a library was installed just now, reboot once more. Otherwise look for $PACKAGE in logcat right after boot."
fi
