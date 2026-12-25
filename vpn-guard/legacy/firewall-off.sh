#!/bin/bash
# Снимает запрет. Запуск: sudo bash firewall-off.sh
[ "$(id -u)" = 0 ] || { echo "Нужен sudo"; exit 1; }
launchctl bootout system/local.vpn-only 2>/dev/null
/sbin/pfctl -a com.apple/250.vpn-only -F rules 2>/dev/null
rm -f /Library/LaunchDaemons/local.vpn-only.plist "/Library/Application Support/vpn-only/rules.conf" "/Library/Application Support/vpn-only/apply.sh"
rmdir "/Library/Application Support/vpn-only" 2>/dev/null
echo "Запрет снят."
