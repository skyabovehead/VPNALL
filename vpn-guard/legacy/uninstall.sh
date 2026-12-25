#!/bin/bash
# Удаляет агент и возвращает VPN, если скрипт его отключил.
DIR="$HOME/Library/Application Support/vpn-profile-switch"
launchctl bootout "gui/$(id -u)/local.vpn-profile-switch" 2>/dev/null
sleep 12
[ -f "$DIR/vpn-switch.sh" ] && /bin/bash "$DIR/vpn-switch.sh" back
rm -f "$HOME/Library/LaunchAgents/local.vpn-profile-switch.plist" "$DIR/vpn-switch.sh"
if [ -f "$DIR/paused-service" ]; then echo "VPN не поднялся: открой Proton VPN и подключись вручную."; fi
echo "Удалено."
