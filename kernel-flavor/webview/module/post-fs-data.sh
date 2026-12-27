#!/system/bin/sh
# Shows the system an APK of your own in the place of the WebView seeded by the OTA, before the package manager
# looks at the system apps. Nothing on the (verified, read-only) product partition changes: without the APK,
# with the module disabled or removed, the seeded WebView is back after a reboot.
APK=/data/adb/webview-swap/WebViewGoogle.apk
TARGET=/product/app/WebViewGoogle/WebViewGoogle.apk
LOG=/data/adb/webview-swap/last.log

mkdir -p /data/adb/webview-swap
{
  date
  if [ ! -f "$TARGET" ]; then
    echo "This OS has no seeded WebView at $TARGET, nothing to replace"
  elif [ ! -s "$APK" ]; then
    echo "No APK at $APK, leaving the seeded WebView in place"
  else
    chown 0:0 "$APK"
    chmod 644 "$APK"
    chcon u:object_r:system_file:s0 "$APK"
    if mount -o bind,ro "$APK" "$TARGET"; then
      echo "Mounted $APK over $TARGET"
    else
      echo "Mounting $APK over $TARGET failed"
    fi
  fi
} > "$LOG" 2>&1
