#!/bin/bash
# Запускать в профиле mac, без sudo.
set -e
SRC="$(cd "$(dirname "$0")" && pwd)"
DIR="$HOME/Library/Application Support/vpn-profile-switch"
PL="$HOME/Library/LaunchAgents/local.vpn-profile-switch.plist"
mkdir -p "$DIR" "$HOME/Library/LaunchAgents"
cp "$SRC/vpn-switch.sh" "$DIR/"; chmod 755 "$DIR/vpn-switch.sh"
cat > "$PL" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>local.vpn-profile-switch</string>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>$DIR/vpn-switch.sh</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><true/>
<key>ExitTimeOut</key><integer>20</integer>
</dict></plist>
P
plutil -lint "$PL"
launchctl bootstrap "gui/$(id -u)" "$PL"
echo "Установлено. Журнал: $DIR/log.txt"
