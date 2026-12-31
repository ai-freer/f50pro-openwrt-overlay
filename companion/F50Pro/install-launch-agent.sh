#!/bin/bash
set -euo pipefail

LABEL="org.f50pro.Companion"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

if [ "${1:-}" = "--uninstall" ]; then
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    rm -f "$PLIST_PATH"
    echo "Uninstalled $LABEL ($PLIST_PATH)"
    exit 0
fi

APP_PATH="${APP_PATH:-$HOME/Applications/F50 Pro.app}"
EXEC_PATH="$APP_PATH/Contents/MacOS/F50Pro"
if [ ! -x "$EXEC_PATH" ]; then
    echo "ERROR: executable not found: $EXEC_PATH" >&2
    exit 1
fi

mkdir -p "$(dirname "$PLIST_PATH")"
TMP_PLIST="$(mktemp "${PLIST_PATH}.tmp.XXXXXX")"
trap 'rm -f "$TMP_PLIST"' EXIT

cat > "$TMP_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$EXEC_PATH</string>
		<string>--launchd-usb-event</string>
	</array>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>ThrottleInterval</key>
	<integer>1</integer>
	<key>LaunchEvents</key>
	<dict>
		<key>com.apple.iokit.matching</key>
		<dict>
			<key>f50pro-openwrt-usb</key>
			<dict>
				<key>IOProviderClass</key>
				<string>IOUSBHostDevice</string>
				<key>idVendor</key>
				<integer>7531</integer>
				<key>idProduct</key>
				<integer>260</integer>
				<key>IOMatchLaunchStream</key>
				<true/>
			</dict>
			<key>f50pro-android-usb</key>
			<dict>
				<key>IOProviderClass</key>
				<string>IOUSBHostDevice</string>
				<key>idVendor</key>
				<integer>6610</integer>
				<key>idProduct</key>
				<integer>4948</integer>
				<key>IOMatchLaunchStream</key>
				<true/>
			</dict>
		</dict>
	</dict>
</dict>
</plist>
EOF

plutil -lint "$TMP_PLIST" >/dev/null
mv -f "$TMP_PLIST" "$PLIST_PATH"
chmod 644 "$PLIST_PATH"

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
launchctl bootstrap "$DOMAIN" "$PLIST_PATH"
echo "Installed and bootstrapped $LABEL -> $EXEC_PATH"
