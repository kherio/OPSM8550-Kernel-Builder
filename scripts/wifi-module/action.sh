#!/system/bin/sh
# Entry point for the manager app's "Action" button: (re)load the driver.
MODDIR="${0%/*}"
exec sh "$MODDIR/nh-wifi.sh" reload
