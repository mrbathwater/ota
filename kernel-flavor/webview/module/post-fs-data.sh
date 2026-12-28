#!/system/bin/sh
# Shows the system the APKs from /data/adb/webview-swap/apk in the place of the WebView seeded by the OTA,
# before the package manager looks at the system apps. Nothing on the (verified, read-only) product partition
# changes: without APKs, with the module disabled or removed, the seeded WebView is back after a reboot.
# The package manager accepts another signature for a system app and keeps the app's data.
MODDIR=${0%/*}
. "$MODDIR/common.sh"

mkdir -p "$APKS" "$LIBRARIES"
: > "$LOG"
if [ ! -d "$TARGET" ]; then
  log "This OS has no seeded WebView at $TARGET, nothing to replace"
elif ! has_apks "$APKS"; then
  log "No APK in $APKS, leaving the seeded WebView in place"
else
  # What a directory of a system app looks like
  chown -R 0:0 "$APKS"
  chmod 755 "$APKS"
  chmod 644 "$APKS"/*.apk
  chcon -R u:object_r:system_file:s0 "$APKS"
  if mount -o bind,ro "$APKS" "$TARGET"; then
    log "Mounted $APKS over $TARGET: $(cd "$APKS" && echo *.apk)"
  else
    log "Mounting $APKS over $TARGET failed"
  fi
fi
